// Runs main() in-process against the fixture spool and a stub admin API.
process.env.TZ = "UTC";

import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { gzipSync } from "node:zlib";
import { loadAliases, normalizeSupportId, sanitizeAlias } from "../lib/aliases.mjs";
import { main } from "../lib/cli.mjs";
import { analyze, leakHint, sparkline } from "../lib/health.mjs";
import { globMatcher, mergeSort, severityMatcher } from "../lib/records.mjs";
import { supportIdOf } from "../lib/sources.mjs";
import { parseDuration, parseTime, resolveWindow } from "../lib/time.mjs";
import { buildRecords, CONV, INSTALL, NOW, SESSION, startStub, SUPPORT_ID, T0, TOKEN, writeActivationSpool, writeSpool } from "./fixtures.mjs";

let stub;
let spool;
before(async () => {
  stub = await startStub();
  spool = writeSpool();
});
after(() => stub.close());

async function run(args, env = {}) {
  let stdout = "";
  let stderr = "";
  const code = await main(args, {
    stdout: (s) => (stdout += s),
    stderr: (s) => (stderr += s),
    env: { HOME: "/nonexistent", DIRI_TELEMETRY_URL: stub.url, DIRI_TELEMETRY_ADMIN_TOKEN: TOKEN, ...env },
    now: NOW,
    isTTY: false,
  });
  return { code, stdout, stderr };
}

describe("time", () => {
  it("parses durations, clock times, dates and epoch ms", () => {
    assert.equal(parseDuration("1h30m"), 5_400_000);
    assert.equal(parseDuration("alex"), null);
    assert.equal(parseTime("2h", NOW), NOW - 7_200_000);
    assert.equal(parseTime("2026-09-27 23:40", NOW), T0);
    assert.equal(parseTime("23:40", NOW), T0);
    assert.equal(parseTime(String(T0), NOW), T0);
    assert.equal(parseTime("2026-09-27T23:40:00Z", NOW), T0);
    assert.throws(() => parseTime("yesterday-ish", NOW));
  });

  it("centres --around on a --window", () => {
    assert.deepEqual(resolveWindow({ around: "23:40", window: "20m" }, NOW, "1h"), { since: T0 - 600_000, until: T0 + 600_000 });
    assert.deepEqual(resolveWindow({}, NOW, "1h"), { since: NOW - 3_600_000, until: NOW });
  });
});

describe("records", () => {
  it("matches kind globs and severity specs", () => {
    assert.ok(globMatcher("session.*")("session.exit"));
    assert.ok(!globMatcher("session.*")("holder.spawn"));
    assert.ok(globMatcher("rpc.*,panic")("panic"));
    assert.ok(severityMatcher("warn+")("incident"));
    assert.ok(!severityMatcher("warn+")("info"));
    assert.ok(severityMatcher("warn,error")("warn"));
    assert.throws(() => severityMatcher("loud"));
  });

  it("merges processes by time then sequence and drops duplicates", () => {
    const a = { t: 5, seq: 2, p: "engine", pid: 1, k: "a", s: "info", f: {} };
    const b = { t: 5, seq: 1, p: "app", pid: 2, k: "b", s: "info", f: {} };
    const c = { t: 4, seq: 9, p: "holder", pid: 3, k: "c", s: "info", f: {} };
    assert.deepEqual(mergeSort([a, b, c, { ...a }]).map((r) => r.k), ["c", "b", "a"]);
  });

  it("computes the Support ID like the recorder", () => {
    assert.equal(supportIdOf("00000000-0000-0000-0000-000000000000"), "D-00000000");
    assert.equal(supportIdOf("ffffffff-ff00-0000-0000-000000000000"), "D-ZZZZZZZZ");
    assert.equal(supportIdOf(INSTALL), SUPPORT_ID);
  });
});

describe("health analysis", () => {
  it("draws sparklines and flags a rising floor, not a flat noisy series", () => {
    assert.equal(sparkline([1, 2, 3, 4, 5, 6, 7, 8], 8), "▁▂▃▄▅▆▇█");
    const procs = analyze(buildRecords());
    const engine = procs.find((p) => p.proc === "engine");
    const app = procs.find((p) => p.proc === "app");
    assert.ok(engine.hints.some((h) => h.startsWith("rss_mb floor +")), engine.hints.join("; "));
    assert.deepEqual(app.hints, []);
    assert.ok(app.timings.frame_ms.length > 300);
    assert.equal(leakHint("rss_mb", [{ t: 0, v: 1 }]), null);
  });
});

describe("remote commands", () => {
  it("who finds an install by name and prints its Support ID", async () => {
    const { code, stdout } = await run(["who", "alex"]);
    assert.equal(code, 0);
    assert.match(stdout, new RegExp(`${SUPPORT_ID}\\s+alex\\s+0\\.9\\.0`));
    assert.ok(stub.requests.includes("/v1/admin/installs?q=alex"));
  });

  it("incidents resolves who, lists newest first and suggests the timeline", async () => {
    const { stdout } = await run(["incidents", "alex", "--since", "7d"]);
    const lines = stdout.split("\n");
    assert.match(lines[0], /alex \(D-190EEHZT\).*3 errors\/incidents/);
    assert.match(lines[1], /^09-27 23:45:00\.000 app\s+900 ! panic\s+message="index out of bounds"/);
    assert.match(stdout, /session\.resume_failed\s+session=s_26bf32debd4c agent=claude-code conv=0a40e747/);
    assert.match(stdout, /next: diri-debug timeline alex --around "2026-09-27 23:45" --window 20m/);
  });

  it("incidents across installs name each install; filters by kind glob", async () => {
    const { stdout } = await run(["incidents", "--kind", "session.*"]);
    assert.match(stdout, /^all installs: 2 errors/);
    assert.match(stdout, /D-190EEHZT alex\s+09-27/);
    assert.doesNotMatch(stdout, /panic/);
  });

  it("top groups by signature", async () => {
    const { stdout } = await run(["top", "--since", "7d"]);
    assert.match(stdout, /1\s+1\s+incident\s+.*0\.9\.0\s+panic:diri_term::grid::Grid::resize/);
    assert.match(stdout, /session\.resume_failed:no_conversation/);
  });

  it("timeline merges batches across processes, folds health and shows alex's failure in one screen", async () => {
    const { code, stdout } = await run(["timeline", "alex", "--around", "2026-09-27 23:38", "--window", "10m"]);
    assert.equal(code, 0);
    const body = stdout.split("\n").filter((l) => /^\d\d-\d\d /.test(l));
    const kinds = body.map((l) => l.split(/\s+/)[4] === "!" || l.split(/\s+/)[4] === "W" ? l.split(/\s+/)[5] : l.split(/\s+/)[4]);
    assert.deepEqual(kinds, ["rpc.slow", "session.spawn", "holder.spawn", "session.exit", "session.resume_failed", "terminal.mouse_mode_stuck"]);
    // Sorted by time across engine, holder and app.
    const times = body.map((l) => l.slice(0, 18));
    assert.deepEqual(times, [...times].sort());
    assert.match(stdout, /health\/metrics \(\d+ samples folded/);
    assert.match(stdout, /engine 812: \d+ samples\s+rss \d+/);
    // Only batches overlapping the window were fetched.
    const fetched = stub.requests.filter((r) => r.startsWith("/v1/admin/batch?")).length;
    assert.ok(fetched >= 1 && fetched < stub.batches.length, `fetched ${fetched} of ${stub.batches.length}`);
  });

  it("timeline filters by session and emits JSON", async () => {
    const { stdout } = await run(["timeline", SUPPORT_ID, "--since", "2026-09-27 23:30", "--until", "2026-09-27 23:50", "--session", SESSION, "--json"]);
    const doc = JSON.parse(stdout);
    assert.equal(doc.install.install, INSTALL);
    assert.deepEqual(doc.records.map((r) => r.k), ["session.spawn", "holder.spawn", "session.exit", "session.resume_failed", "terminal.mouse_mode_stuck"]);
  });

  it("timeline dedupes a batch delivered twice", async () => {
    const { stdout } = await run(["timeline", "alex", "--around", "23:45", "--window", "2m", "--kind", "panic", "--json"]);
    assert.equal(JSON.parse(stdout).records.length, 1);
  });

  it("health plots per-process trends with a leak hint", async () => {
    const { stdout } = await run(["health", "alex", "--since", "24h"]);
    assert.match(stdout, /^engine 812 /m);
    assert.match(stdout, /^ {2}rss_mb\s+[▁▂▃▄▅▆▇█]+\s+\d+/m);
    assert.match(stdout, /^ {2}frame_ms p99\s+[▁▂▃▄▅▆▇█]+/m);
    assert.match(stdout, /⚠ leak\? rss_mb floor \+\d+ over 6h/);
    assert.doesNotMatch(stdout.split("engine 812")[0], /leak/, "the flat, noisy app series is not a leak");
  });

  it("sessions groups conversations under their session", async () => {
    const { stdout } = await run(["sessions", "alex"]);
    assert.match(stdout, /s_26bf32debd4c\s+claude-code/);
    assert.match(stdout, new RegExp(`conv ${CONV}`));
  });

  it("find locates the install from a conversation uuid", async () => {
    const { stdout } = await run(["find", CONV]);
    assert.match(stdout, /alex \(D-190EEHZT\).*session s_26bf32debd4c conv 0a40e747/);
    assert.match(stdout, /next: diri-debug timeline D-190EEHZT --session s_26bf32debd4c/);
    const json = JSON.parse((await run(["find", CONV, "--json"])).stdout);
    assert.equal(json.matches[0].install, INSTALL);
  });

  it("budget shows R2 usage against the spend caps", async () => {
    const { code, stdout } = await run(["budget"]);
    assert.equal(code, 0);
    assert.match(stdout, /writes\s+450000 \/ 900000\s+50\.0%/);
    assert.match(stdout, /stored\s+0\.90 GB \/ 9\.00 GB\s+10\.0%/);
  });

  it("raw prints a batch decompressed", async () => {
    const { stdout } = await run(["raw", stub.batches[0].r2_key]);
    assert.match(stdout.split("\n")[0], /"type":"batch"/);
    assert.equal(stdout.trim().split("\n").length, stub.batches[0].records.length + 1);
  });

  it("every command supports --json", async () => {
    for (const args of [["who", "alex"], ["incidents", "alex"], ["top"], ["health", "alex"], ["sessions", "alex"]]) {
      const { code, stdout } = await run([...args, "--json"]);
      assert.equal(code, 0, args.join(" "));
      assert.doesNotThrow(() => JSON.parse(stdout), args.join(" "));
    }
  });

  it("fails clearly without configuration or with a bad token", async () => {
    const missing = await run(["who", "alex"], { DIRI_TELEMETRY_URL: "" });
    assert.equal(missing.code, 1);
    assert.match(missing.stderr, /DIRI_TELEMETRY_URL/);
    const bad = await run(["who", "alex"], { DIRI_TELEMETRY_ADMIN_TOKEN: "wrong" });
    assert.match(bad.stderr, /HTTP 401/);
    const unknown = await run(["timeline", "nobody"]);
    assert.match(unknown.stderr, /no install matches "nobody"/);
  });
});

describe("activation funnel", () => {
  it("asks the Worker for a cohort window and prints conversion per step", async () => {
    const { code, stdout } = await run(["funnel", "--since", "7d", "--version", "0.9.0"]);
    assert.equal(code, 0);
    const asked = stub.requests.filter((r) => r.startsWith("/v1/admin/funnel")).at(-1);
    assert.match(asked, new RegExp(`since=${NOW - 7 * 86_400_000}&until=${NOW}&version=0\\.9\\.0`));
    assert.match(stdout, /new installs first launched .* v0\.9\.0: 10/);
    assert.match(stdout, /agent_ready\s+8\s+80\.0%\s+80\.0%\s+45\.0s\s+onboarding_install 5, preexisting 3/);
    assert.match(stdout, /first_helper\s+1\s+10\.0%\s+33\.3%\s+2h/);
    assert.match(stdout, /returned\s+4\s+40\.0%\s+-/);
    assert.match(stdout, /25 preexisting installs in the window are left out/);
    const json = JSON.parse((await run(["funnel", "--json"])).stdout);
    assert.equal(json.new.installs, 10);
    assert.match((await run(["funnel", "--preexisting"])).stdout, /preexisting \(upgraded\) installs .*: 25/);
  });

  it("shows this Mac's milestones with the events that recorded them", async () => {
    const dir = writeActivationSpool();
    const { code, stdout } = await run(["local", "activation", "--dir", dir]);
    assert.equal(code, 0);
    assert.match(stdout, /baseline 2026-09-27 23:40\s+new install/);
    assert.match(stdout, /✓ first_launch\s+2026-09-27 23:40/);
    assert.match(stdout, /✓ agent_ready\s+2026-09-27 23:41\s+\+2m\s+app\s+agent=claude-code source=onboarding_install agents=1/);
    assert.match(stdout, /✓ first_session .* engine\s+agent=claude-code mode=fresh helper=false/);
    assert.match(stdout, /\s{2}second_session\s+not yet/);
    const json = JSON.parse((await run(["local", "funnel", "--dir", dir, "--json"])).stdout);
    assert.equal(json.origin.preexisting, false);
    assert.deepEqual(
      json.steps.filter((s) => s.reached_t !== null).map((s) => s.step),
      ["first_launch", "agent_ready", "first_session"],
    );
    // A Mac that never ran a tracking build says so instead of failing.
    assert.match((await run(["local", "activation", "--dir", spool])).stdout, /no activation baseline/);
    assert.match((await run(["funnel", "--dir", dir], { DIRI_TELEMETRY_URL: "" })).stderr, /DIRI_TELEMETRY_URL/);
  });
});

describe("tips", () => {
  it("counts each tip's installs, best seen first, and the welcome's choices", async () => {
    const { code, stdout } = await run(["tips", "--since", "7d"]);
    assert.equal(code, 0);
    assert.ok(stub.requests.some((r) => r.startsWith(`/v1/admin/marks?since=${NOW - 7 * 86_400_000}`)));
    assert.match(stdout, /tip\s+shown\s+clicked\s+closed\s+did it\s+knew\s+did it\/shown/);
    assert.match(stdout, /tag_agent\s+10\s+4\s+0\s+5\s+3\s+50\.0%/);
    assert.match(stdout, /events\s+3\s+0\s+0\s+0\s+0\s+0\.0%/);
    assert.ok(stdout.indexOf("tag_agent") < stdout.indexOf("events"));
    assert.match(stdout, /intro_watched\s+9/);
    assert.equal(JSON.parse((await run(["tips", "--json"])).stdout).marks.length, 7);
  });
});

describe("local spool", () => {
  it("timeline reads open and sealed files from every process", async () => {
    const { code, stdout } = await run(["local", "timeline", "--dir", spool, "--around", "23:38", "--window", "10m"]);
    assert.equal(code, 0);
    assert.match(stdout.split("\n")[0], /^alex \(D-190EEHZT\).*6 records \(2 errors\/incidents\) from 6 spool files, 3 unreadable lines/);
    assert.match(stdout, /holder\s+4242 ! session\.exit\s+session=s_26bf32debd4c code=exit_1/);
  });

  it("incidents, top, health, sessions and find work over the spool", async () => {
    assert.match((await run(["local", "incidents", "--dir", spool, "--since", "7d"])).stdout, /this Mac: 3 errors\/incidents/);
    assert.match((await run(["local", "top", "--dir", spool, "--since", "7d"])).stdout, /panic:diri_term::grid::Grid::resize/);
    assert.match((await run(["local", "health", "--dir", spool, "--since", "24h"])).stdout, /leak\? rss_mb/);
    assert.match((await run(["local", "sessions", "--dir", spool])).stdout, /s_older\s+codex/);
    assert.match((await run(["local", "find", CONV, "--dir", spool])).stdout, /session s_26bf32debd4c/);
  });

  it("filters by --sev and --proc", async () => {
    const { stdout } = await run(["local", "timeline", "--dir", spool, "--since", "7h", "--sev", "warn+", "--proc", "engine", "--json"]);
    const kinds = JSON.parse(stdout).records.map((r) => r.k);
    assert.deepEqual(kinds, ["rpc.slow", "session.resume_failed"]);
  });

  it("reports a missing spool", async () => {
    const { code, stderr } = await run(["local", "--dir", "/nonexistent/spool"]);
    assert.equal(code, 1);
    assert.match(stderr, /no spool at/);
  });
});

describe("local aliases", () => {
  const ANON_INSTALL = "22222222-2222-4222-8222-222222222222";
  const ANON_SID = supportIdOf(ANON_INSTALL);
  const ANON_INSTALL_2 = "33333333-3333-4333-8333-333333333333";
  const ANON_SID_2 = supportIdOf(ANON_INSTALL_2);
  const ANON_SESSION = "s_anon12345678";
  let aliasStub;
  let tmpDir;

  before(async () => {
    tmpDir = mkdtempSync(join(tmpdir(), "diri-aliases-"));
    const header = { v: 1, type: "batch", install: ANON_INSTALL, support_id: ANON_SID, app_version: "2.0.0", sent_at: T0 + 1000, lines: 1 };
    const rec = { t: T0, seq: 1, p: "app", pid: 77, k: "crash.report", s: "incident", f: { signature: "main.odin:12 bounds_check" } };
    const batch = {
      r2_key: `v1/${ANON_INSTALL}/2026-09-27/${T0}-00000001.ndjson.gz`,
      t_min: T0,
      t_max: T0,
      received_at: T0 + 1000,
      body: gzipSync(`${JSON.stringify(header)}\n${JSON.stringify(rec)}\n`),
      records: [rec],
    };
    aliasStub = await startStub({
      extraInstalls: [
        {
          install: ANON_INSTALL,
          support_id: ANON_SID,
          name: null,
          app_version: "2.0.0",
          os: "macos",
          os_version: "15.4",
          arch: "aarch64",
          first_seen: T0 - 86_400_000,
          last_seen: NOW - 10_000,
        },
        {
          install: ANON_INSTALL_2,
          support_id: ANON_SID_2,
          name: null,
          app_version: "2.0.0",
          os: "macos",
          os_version: "15.4",
          arch: "aarch64",
          first_seen: T0 - 86_400_000,
          last_seen: NOW - 20_000,
        },
      ],
      extraIncidents: [
        {
          id: 99,
          install: ANON_INSTALL,
          name: null,
          support_id: ANON_SID,
          t: T0 + 10 * 60_000,
          seq: 1,
          proc: "app",
          pid: 77,
          kind: "crash.report",
          sev: "incident",
          session: null,
          conv: null,
          agent: null,
          code: null,
          signature: "crash.report:main.odin:12 bounds_check",
          app_version: "2.0.0",
          fields: { signature: "main.odin:12 bounds_check" },
        },
      ],
      extraSessions: {
        [ANON_INSTALL]: [{ session: ANON_SESSION, conv: "", agent: "claude-code", first_t: T0 - 60_000, last_t: T0 }],
      },
      extraBatches: {
        [ANON_INSTALL]: [batch],
      },
    });
  });

  after(async () => {
    await aliasStub.close();
    rmSync(tmpDir, { recursive: true, force: true });
  });

  async function runAlias(args, env = {}) {
    let stdout = "";
    let stderr = "";
    const code = await main(args, {
      stdout: (s) => (stdout += s),
      stderr: (s) => (stderr += s),
      env: { HOME: "/nonexistent", DIRI_TELEMETRY_URL: aliasStub.url, DIRI_TELEMETRY_ADMIN_TOKEN: TOKEN, ...env },
      now: NOW,
      isTTY: false,
    });
    return { code, stdout, stderr };
  }

  it("normalizes Support IDs and sanitizes alias names", () => {
    assert.equal(normalizeSupportId("d-190eehzt"), "D-190EEHZT");
    assert.equal(normalizeSupportId("d190eehzt"), "D-190EEHZT");
    assert.equal(normalizeSupportId("bad"), null);
    assert.equal(sanitizeAlias("  cristi\n\x1b "), "cristi");
  });

  it("manages aliases locally via alias set/list/rm without remote config", async () => {
    const file = join(tmpDir, "cli-aliases.json");
    const offline = { DIRI_TELEMETRY_URL: "", DIRI_TELEMETRY_ADMIN_TOKEN: "", DIRI_DEBUG_ALIASES: file };

    assert.match((await runAlias(["alias", "list"], offline)).stdout, /\(no aliases\)/);

    const setRes = await runAlias(["alias", "set", ANON_SID.toLowerCase(), "cristian"], offline);
    assert.equal(setRes.code, 0);
    assert.match(setRes.stdout, new RegExp(`${ANON_SID} → cristian`));
    assert.deepEqual(JSON.parse(readFileSync(file, "utf8")), { [ANON_SID]: "cristian" });

    const listRes = await runAlias(["alias"], offline);
    assert.equal(listRes.code, 0);
    assert.match(listRes.stdout, new RegExp(`${ANON_SID}\\s+cristian`));

    const listJson = JSON.parse((await runAlias(["alias", "list", "--json"], offline)).stdout);
    assert.deepEqual(listJson, { aliases: { [ANON_SID]: "cristian" } });

    const rmRes = await runAlias(["alias", "rm", ANON_SID], offline);
    assert.equal(rmRes.code, 0);
    assert.match(rmRes.stdout, new RegExp(`removed ${ANON_SID} \\(cristian\\)`));
    assert.deepEqual(loadAliases(offline), {});

    // Also supports removing by alias name, and rejects bad Support IDs.
    await runAlias(["alias", "set", ANON_SID, "cristian"], offline);
    assert.equal((await runAlias(["alias", "rm", "cristian"], offline)).code, 0);
    const bad = await runAlias(["alias", "set", "not-an-id", "cristian"], offline);
    assert.equal(bad.code, 1);
    assert.match(bad.stderr, /invalid Support ID/);
  });

  it("loads aliases from ~/.config/diri-debug/aliases.json when DIRI_DEBUG_ALIASES is unset", async () => {
    const home = join(tmpDir, "home-default");
    const setRes = await runAlias(["alias", "set", ANON_SID, "sam"], { HOME: home, DIRI_TELEMETRY_URL: "" });
    assert.equal(setRes.code, 0);
    assert.deepEqual(loadAliases({ HOME: home }), { [ANON_SID]: "sam" });
  });

  it("filters and displays unnamed installs using local aliases across commands", async () => {
    const file = join(tmpDir, "friends.json");
    writeFileSync(file, JSON.stringify({ [ANON_SID]: "cristian", [ANON_SID_2]: "cristina" }));
    const env = { DIRI_DEBUG_ALIASES: file };

    // `who` with no query displays local alias next to support_id when server name is null.
    const whoAll = await runAlias(["who"], env);
    assert.equal(whoAll.code, 0);
    assert.match(whoAll.stdout, new RegExp(`${ANON_SID}\\s+cristian\\s+2\\.0\\.0`));

    // `who`, `--alias`, and `--name` find the unnamed install via local alias.
    for (const args of [["who", "cristian"], ["who", "--alias", "cristian"], ["who", "--name", "cristian"]]) {
      const res = await runAlias(args, env);
      assert.equal(res.code, 0, args.join(" "));
      assert.match(res.stdout, new RegExp(`${ANON_SID}\\s+cristian\\s+2\\.0\\.0`));
      assert.doesNotMatch(res.stdout, new RegExp(ANON_SID_2));
    }

    // `incidents` across all installs shows local alias next to support_id.
    const allInc = await runAlias(["incidents", "--since", "7d"], env);
    assert.match(allInc.stdout, new RegExp(`${ANON_SID} cristian\\s+`));

    // `incidents` with positional alias, --alias, and --name filters to that install.
    for (const args of [["incidents", "cristian", "--since", "7d"], ["incidents", "--alias", "cristian", "--since", "7d"], ["incidents", "--name", "cristian", "--since", "7d"]]) {
      const res = await runAlias(args, env);
      assert.equal(res.code, 0, args.join(" "));
      assert.match(res.stdout, new RegExp(`^cristian \\(${ANON_SID}\\) 2\\.0\\.0: 1 errors/incidents`));
      assert.match(res.stdout, /crash\.report/);
    }

    // `timeline`, `sessions`, `top`, and `find` resolve and display the local alias.
    const tl = await runAlias(["timeline", "cristian", "--around", "2026-09-27 23:40", "--window", "10m"], env);
    assert.equal(tl.code, 0);
    assert.match(tl.stdout, new RegExp(`^cristian \\(${ANON_SID}\\)`));
    assert.match(tl.stdout, /crash\.report/);

    const sess = await runAlias(["sessions", "--alias", "cristian"], env);
    assert.equal(sess.code, 0);
    assert.match(sess.stdout, new RegExp(`^cristian \\(${ANON_SID}\\): 1 sessions`));

    const topRes = await runAlias(["top", "--alias", "cristian", "--since", "7d"], env);
    assert.equal(topRes.code, 0);
    assert.match(topRes.stdout, /crash\.report:main\.odin:12 bounds_check/);

    const found = await runAlias(["find", ANON_SESSION], env);
    assert.equal(found.code, 0);
    assert.match(found.stdout, new RegExp(`cristian \\(${ANON_SID}\\)`));

    // JSON output keeps server `name: null` and adds local `alias`.
    const whoJson = JSON.parse((await runAlias(["who", "cristian", "--json"], env)).stdout);
    assert.equal(whoJson.installs.length, 1);
    assert.equal(whoJson.installs[0].name, null);
    assert.equal(whoJson.installs[0].alias, "cristian");

    // Ambiguous substring matching multiple local aliases lists them with their aliases.
    const ambig = await runAlias(["timeline", "cristi", "--around", "23:40"], env);
    assert.equal(ambig.code, 1);
    assert.match(ambig.stderr, /matches 2 installs/);
    assert.match(ambig.stderr, new RegExp(`${ANON_SID}\\s+cristian`));
    assert.match(ambig.stderr, new RegExp(`${ANON_SID_2}\\s+cristina`));
  });

  it("reports a malformed aliases file clearly", async () => {
    const badFile = join(tmpDir, "bad-aliases.json");
    writeFileSync(badFile, "{not json");
    const res = await runAlias(["who"], { DIRI_DEBUG_ALIASES: badFile });
    assert.equal(res.code, 1);
    assert.match(res.stderr, /bad-aliases\.json/);
  });
});
