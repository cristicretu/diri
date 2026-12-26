// Deterministic fixture: alex's evening. A Claude tab resumed a
// conversation Claude never wrote and dropped to zsh; the Engine's memory
// crept up all evening. Written as a spool (for `local`) and served as
// gzip batches by a stub admin API (for the remote commands).

import { createServer } from "node:http";
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { gzipSync } from "node:zlib";

export const INSTALL = "0a40e747-fa0c-4e9a-b755-c195ab079cda";
export const SUPPORT_ID = "D-190EEHZT";
export const TOKEN = "fixture-token";
export const CONV = "0a40e747-fa0c-4e9a-b755-c195ab079cda";
export const OTHER_CONV = "5b1d2e3f-0000-4000-8000-000000000001";
export const SESSION = "s_26bf32debd4c";
/** 2026-09-27 23:40:00 UTC; tests run with TZ=UTC. */
export const T0 = Date.UTC(2026, 8, 27, 23, 40);
export const NOW = T0 + 30 * 60_000;
const MIN = 60_000;

const seqs = new Map();
function rec(t, p, pid, k, s, f = {}) {
  const key = `${p}:${pid}`;
  const seq = (seqs.get(key) ?? 0) + 1;
  seqs.set(key, seq);
  return { t, seq, p, pid, k, s, f };
}

export function buildRecords() {
  seqs.clear();
  const out = [];
  const start = T0 - 6 * 60 * MIN;
  out.push(rec(start, "engine", 812, "process.start", "info", { version: "0.9.0", os: "macos", arch: "aarch64", debug_build: false }));
  out.push(rec(start + 500, "app", 900, "process.start", "info", { version: "0.9.0", os: "macos", arch: "aarch64", debug_build: false }));
  for (let i = 0; i <= 370; i += 1) {
    const t = start + i * MIN + 1000;
    // Engine: a floor that keeps rising (leak). App: flat with noise.
    out.push(rec(t, "engine", 812, "health", "info", { uptime_s: i * 60, rss_mb: 200 + i * 0.6 + (i % 7), footprint_mb: 180 + i * 0.5, cpu_pct: 1.5, threads: 30, fds: 40 + (i % 3), fd_limit: 10240, sessions_live: 3 }));
    out.push(rec(t + 200, "app", 900, "health", "info", { uptime_s: i * 60, rss_mb: 300 + (i % 11), footprint_mb: 280, cpu_pct: 4 + (i % 5), threads: 50, fds: 60, fd_limit: 10240 }));
    out.push(rec(t + 400, "app", 900, "metrics", "info", { window_s: 60, counters: { frames: 3600 }, timings: { frame_ms: { n: 3600, avg: 6, p50: 5, p90: 9, p99: 12 + (i === 365 ? 180 : 0), max: 40 }, "rpc.session_attach": { n: 2, avg: 3, p50: 3, p90: 4, p99: 5, max: 5 } } }));
  }
  out.push(rec(T0 - 4 * 60 * MIN, "engine", 812, "session.spawn", "info", { session: "s_older", agent: "codex", mode: "new", conv: OTHER_CONV }));
  out.push(rec(T0 - 3 * MIN, "engine", 812, "rpc.slow", "warn", { method: "session.list", ms: 850 }));
  out.push(rec(T0 - 2 * MIN, "engine", 812, "session.spawn", "info", { session: SESSION, agent: "claude-code", mode: "resume", conv: CONV }));
  out.push(rec(T0 - 2 * MIN + 400, "holder", 4242, "holder.spawn", "info", { session: SESSION, pid: 4243 }));
  out.push(rec(T0 - 2 * MIN + 2500, "holder", 4242, "session.exit", "incident", { session: SESSION, code: "exit_1", exit: 1, ms: 2100 }));
  out.push(rec(T0 - 2 * MIN + 2600, "engine", 812, "session.resume_failed", "incident", { session: SESSION, agent: "claude-code", conv: CONV, code: "no_conversation" }));
  out.push(rec(T0 - MIN + 10_000, "app", 900, "terminal.mouse_mode_stuck", "warn", { session: SESSION, mode: 1003, window: "w1" }));
  out.push(rec(T0 + 5 * MIN, "app", 900, "panic", "incident", { message: "index out of bounds", location: "crates/diri-term/src/grid.rs:88:9", thread: "main", signature: "diri_term::grid::Grid::resize", frames: ["diri_term::grid::Grid::resize", "diri_app::root::render"] }));
  return out.sort((a, b) => a.t - b.t);
}

const line = (r) => JSON.stringify(r);

/** Writes the fixture as a spool: per-process files, some sealed, some open, plus one junk line. */
export function writeSpool() {
  const state = mkdtempSync(join(tmpdir(), "diri-debug-"));
  const telemetry = join(state, "telemetry");
  const dir = join(telemetry, "spool");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(telemetry, "install.json"), JSON.stringify({ install_id: INSTALL, created_ms: T0 - 86_400_000 }));
  writeFileSync(join(telemetry, "config.json"), JSON.stringify({ upload: true, name: "alex" }));
  writeFileSync(join(dir, "offsets.json"), "{}");
  const records = buildRecords();
  const byProc = new Map();
  for (const r of records) {
    const key = `${r.p}-${r.pid}`;
    if (!byProc.has(key)) byProc.set(key, []);
    byProc.get(key).push(r);
  }
  for (const [key, list] of byProc) {
    const half = Math.floor(list.length / 2);
    const start = list[0].t;
    writeFileSync(join(dir, `${key}-${start}-0000.jsonl`), `${list.slice(0, half).map(line).join("\n")}\n`);
    // The open file ends mid-write, like a live process's.
    writeFileSync(join(dir, `${key}-${start}-0001.open`), `${list.slice(half).map(line).join("\n")}\n{"t":17905`);
  }
  return dir;
}

/** Records split into batches as the uploader would (several per window, processes interleaved). */
function buildBatches() {
  const records = buildRecords();
  const batches = [];
  const size = 400;
  for (let i = 0; i < records.length; i += size) {
    const chunk = records.slice(i, i + size);
    const sentAt = chunk[chunk.length - 1].t + 1000;
    const header = { v: 1, type: "batch", install: INSTALL, support_id: SUPPORT_ID, name: "alex", app_version: "0.9.0", sent_at: sentAt, lines: chunk.length };
    // Re-sending the same batch must not duplicate records in a timeline.
    const body = [header, ...chunk].map(line).join("\n");
    batches.push({
      r2_key: `v1/${INSTALL}/2026-09-27/${sentAt}-${String(i).padStart(8, "0")}.ndjson.gz`,
      t_min: chunk[0].t,
      t_max: chunk[chunk.length - 1].t,
      received_at: sentAt,
      body: gzipSync(`${body}\n`),
      records: chunk,
    });
  }
  // A duplicate delivery of the last batch.
  const last = batches[batches.length - 1];
  batches.push({ ...last, r2_key: last.r2_key.replace(/-(\d+)\.ndjson/, "-9$1.ndjson") });
  return batches;
}

/** What the Worker's /v1/admin/funnel answers (its aggregation is tested in telemetry/worker). */
const FUNNEL = (since, until, version) => ({
  since,
  until,
  version,
  truncated: false,
  new: {
    installs: 10,
    steps: [
      { step: "first_launch", installs: 10, of_cohort: 1, of_previous: null, median_s: null },
      { step: "agent_ready", installs: 8, of_cohort: 0.8, of_previous: 0.8, median_s: 45, sources: { onboarding_install: 5, preexisting: 3 } },
      { step: "first_session", installs: 6, of_cohort: 0.6, of_previous: 0.75, median_s: 120 },
      { step: "second_session", installs: 3, of_cohort: 0.3, of_previous: 0.5, median_s: 1800 },
      { step: "first_helper", installs: 1, of_cohort: 0.1, of_previous: 0.333, median_s: 7200 },
      { step: "returned", installs: 4, of_cohort: 0.4, of_previous: null, median_s: 90000 },
    ],
  },
  preexisting: { installs: 25, steps: [] },
});

/**
 * A state dir with this Mac's activation markers and a spool holding the
 * matching events: a new install that installed Claude Code from the
 * welcome and started one session.
 */
export function writeActivationSpool() {
  const state = mkdtempSync(join(tmpdir(), "diri-activation-"));
  const telemetry = join(state, "telemetry");
  const dir = join(telemetry, "spool");
  const markers = join(telemetry, "activation");
  mkdirSync(dir, { recursive: true });
  mkdirSync(markers, { recursive: true });
  writeFileSync(join(telemetry, "install.json"), JSON.stringify({ install_id: INSTALL, created_ms: T0 }));
  writeFileSync(join(markers, "origin.json"), JSON.stringify({ created_ms: T0, preexisting: false }));
  writeFileSync(join(markers, "first_launch.json"), JSON.stringify({ t: T0 }));
  writeFileSync(join(markers, "agent_ready.json"), JSON.stringify({ t: T0 + 95_000 }));
  writeFileSync(join(markers, "first_session.json"), JSON.stringify({ t: T0 + 4 * MIN }));
  const records = [
    { t: T0, seq: 1, p: "app", pid: 900, k: "activation.first_launch", s: "info", f: { preexisting: false, since_first_launch_s: 0 } },
    { t: T0 + 95_000, seq: 2, p: "app", pid: 900, k: "activation.agent_ready", s: "info", f: { agent: "claude-code", source: "onboarding_install", agents: 1, preexisting: false, since_first_launch_s: 95 } },
    { t: T0 + 4 * MIN, seq: 1, p: "engine", pid: 812, k: "activation.first_session", s: "info", f: { agent: "claude-code", mode: "fresh", helper: false, preexisting: false, since_first_launch_s: 240 } },
  ];
  writeFileSync(join(dir, `app-900-${T0}-0000.open`), `${records.map(line).join("\n")}\n`);
  return dir;
}

const INSTALL_ROW = {
  install: INSTALL,
  support_id: SUPPORT_ID,
  name: "alex",
  app_version: "0.9.0",
  os: "macos",
  os_version: "27.0",
  arch: "aarch64",
  first_seen: T0 - 86_400_000,
  last_seen: NOW - 60_000,
};

/**
 * A stub of the Worker's admin API over the fixture. Records every request
 * so tests can assert what the CLI asked for.
 */
export async function startStub(options = {}) {
  const batches = buildBatches();
  const records = buildRecords();
  const allInstalls = [INSTALL_ROW, ...(options.extraInstalls ?? [])];
  const baseIncidents = records
    .filter((r) => r.s === "error" || r.s === "incident")
    .map((r, i) => ({
      id: i + 1,
      install: INSTALL,
      name: "alex",
      support_id: SUPPORT_ID,
      t: r.t,
      seq: r.seq,
      proc: r.p,
      pid: r.pid,
      kind: r.k,
      sev: r.s,
      session: r.f.session ?? null,
      conv: r.f.conv ?? null,
      agent: r.f.agent ?? null,
      code: r.f.code ?? null,
      signature: r.k === "panic" ? `panic:${r.f.signature}` : r.f.code ? `${r.k}:${r.f.code}` : r.k,
      app_version: "0.9.0",
      fields: r.f,
    }))
    .reverse();
  const incidents = [...(options.extraIncidents ?? []), ...baseIncidents].sort((a, b) => b.t - a.t);
  const sessions = [
    { session: SESSION, conv: CONV, agent: "claude-code", first_t: T0 - 2 * MIN, last_t: T0 - 2 * MIN + 2600 },
    { session: SESSION, conv: "", agent: null, first_t: T0 - 2 * MIN + 400, last_t: T0 - MIN + 10_000 },
    { session: "s_older", conv: OTHER_CONV, agent: "codex", first_t: T0 - 4 * 60 * MIN, last_t: T0 - 4 * 60 * MIN },
  ];
  const extraSessionsByInstall = options.extraSessions ?? {};
  const extraBatchesByInstall = options.extraBatches ?? {};
  const requests = [];
  const server = createServer((req, res) => {
    const url = new URL(req.url, "http://stub");
    requests.push(`${url.pathname}${url.search}`);
    const send = (status, body) => {
      res.writeHead(status, { "content-type": "application/json" });
      res.end(JSON.stringify(body));
    };
    if (req.headers.authorization !== `Bearer ${TOKEN}`) return send(401, { error: "unauthorized" });
    const q = url.searchParams;
    const num = (k, d) => (q.has(k) ? Number(q.get(k)) : d);
    if (url.pathname.startsWith("/v1/admin/installs/")) {
      const id = url.pathname.slice("/v1/admin/installs/".length);
      const found = allInstalls.find((i) => i.install === id);
      return found ? send(200, { install: found }) : send(404, { error: "not_found" });
    }
    switch (url.pathname) {
      case "/v1/admin/installs": {
        const term = (q.get("q") ?? "").toLowerCase();
        const matches = allInstalls.filter(
          (i) =>
            !term ||
            (i.name && i.name.toLowerCase().includes(term)) ||
            i.support_id.toLowerCase().startsWith(term) ||
            i.install.startsWith(term),
        );
        return send(200, { installs: matches });
      }
      case "/v1/admin/incidents": {
        const rows = incidents.filter(
          (r) =>
            (!q.get("install") || r.install === q.get("install")) &&
            r.t >= num("since", 0) &&
            r.t <= num("until", Infinity) &&
            (!q.get("sev") || r.sev === q.get("sev")) &&
            (!q.get("session") || r.session === q.get("session")),
        );
        return send(200, { incidents: rows.slice(0, num("limit", 100)) });
      }
      case "/v1/admin/incidents/summary": {
        const groups = new Map();
        for (const r of incidents.filter(
          (r) => (!q.get("install") || r.install === q.get("install")) && r.t >= num("since", 0),
        )) {
          const g = groups.get(r.signature) ?? { signature: r.signature, kind: r.kind, sev: r.sev, count: 0, installs: 1, first_t: r.t, last_t: r.t, versions: [r.app_version ?? "0.9.0"] };
          g.count += 1;
          g.first_t = Math.min(g.first_t, r.t);
          g.last_t = Math.max(g.last_t, r.t);
          groups.set(r.signature, g);
        }
        return send(200, { groups: [...groups.values()].sort((a, b) => b.count - a.count) });
      }
      case "/v1/admin/batches": {
        const since = num("since", 0);
        const until = num("until", Infinity);
        const inst = q.get("install");
        const list = (inst && extraBatchesByInstall[inst]) || batches;
        const rows = list
          .filter((b) => b.t_max >= since && b.t_min <= until)
          .map(({ r2_key, t_min, t_max, received_at }) => ({ r2_key, t_min, t_max, received_at }));
        return send(200, { batches: rows });
      }
      case "/v1/admin/batch": {
        const allBatches = [...batches, ...Object.values(extraBatchesByInstall).flat()];
        const batch = allBatches.find((b) => b.r2_key === q.get("key"));
        if (!batch) return send(404, { error: "not_found" });
        res.writeHead(200, { "content-type": "application/gzip" });
        return res.end(batch.body);
      }
      case "/v1/admin/sessions": {
        const inst = q.get("install");
        return send(200, { sessions: (inst && extraSessionsByInstall[inst]) || sessions });
      }
      case "/v1/admin/funnel":
        return send(200, FUNNEL(num("since", 0), num("until", 0), q.get("version")));
      case "/v1/admin/marks":
        return send(200, {
          since: num("since", 0),
          until: num("until", 0),
          prefix: null,
          marks: [
            { name: "tip.events.shown", new: 2, preexisting: 1 },
            { name: "tip.tag_agent.clicked", new: 4, preexisting: 0 },
            { name: "tip.tag_agent.knew", new: 1, preexisting: 2 },
            { name: "tip.tag_agent.shown", new: 8, preexisting: 2 },
            { name: "tip.tag_agent.used", new: 5, preexisting: 0 },
            { name: "welcome.intro_skipped", new: 3, preexisting: 0 },
            { name: "welcome.intro_watched", new: 9, preexisting: 0 },
          ],
        });
      case "/v1/admin/budget":
        return send(200, {
          month: "2026-09",
          puts: 450000,
          gets: 12,
          bytes: 900000000,
          caps: { puts: 900000, gets: 9000000, bytes: 9000000000 },
        });
      case "/v1/admin/find": {
        const id = q.get("id");
        const matches = [
          ...sessions
            .filter((s) => s.session === id || (s.conv && s.conv === id))
            .map((s) => ({ ...s, install: INSTALL, support_id: SUPPORT_ID, name: "alex", app_version: "0.9.0" })),
          ...Object.entries(extraSessionsByInstall).flatMap(([instId, list]) => {
            const inst = allInstalls.find((i) => i.install === instId);
            return list
              .filter((s) => s.session === id || (s.conv && s.conv === id))
              .map((s) => ({ ...s, install: instId, support_id: inst?.support_id ?? null, name: inst?.name ?? null, app_version: inst?.app_version ?? null }));
          }),
        ];
        return send(200, { matches });
      }
    }
    return send(404, { error: "not_found" });
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address();
  return { url: `http://127.0.0.1:${port}`, requests, close: () => new Promise((r) => server.close(r)), batches };
}
