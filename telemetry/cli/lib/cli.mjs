// diri-debug: "what happened to this person", from the telemetry Worker's
// admin API or a local spool. See ../README.md and telemetry/TELEMETRY.md.

import { displayName, loadAliases, removeAlias, setAlias } from "./aliases.mjs";
import { activationSteps, readActivation, renderActivation, renderFunnel, renderMarks } from "./funnel.mjs";
import { analyze, renderHealth, summarizeHealth } from "./health.mjs";
import { filterRecords, formatRecord, globMatcher, isIncident, isPeriodic, LEGEND, severityMatcher } from "./records.mjs";
import { defaultSpoolDir, loadConfig, LocalSource, RemoteSource } from "./sources.mjs";
import { ago, formatDuration, formatStamp, resolveWindow } from "./time.mjs";

export const USAGE = `diri-debug: investigate a diri user's bug from telemetry

usage:
  diri-debug who [alias | name | support id | uuid prefix]
  diri-debug alias [list] | set <support id> <name> | rm <support id | name>
  diri-debug incidents [who] [--since 7d] [--kind glob] [--sev incident] [--version v] [--session id] [--conv uuid]
  diri-debug top [who] [--since 7d] [--version v] [--kind glob]
  diri-debug timeline <who> --around "2026-09-27 23:40" [--window 20m] | [--since 2h --until 1h]
                      [--session id] [--conv uuid] [--kind 'session.*'] [--sev warn+] [--proc engine] [--all]
  diri-debug health <who> [--since 24h]
  diri-debug sessions <who>
  diri-debug find <session id | conversation uuid>
  diri-debug raw <batch key>
  diri-debug budget                  R2 usage against the spend caps (free tier)
  diri-debug funnel [--since 7d] [--until T] [--version v] [--preexisting]
                                     activation funnel of installs first launched in the window
  diri-debug tips [--since 7d] [--until T]
                                     how many installs saw each tip, clicked it, closed it or did it; the welcome's choices
  diri-debug local [timeline|incidents|top|health|sessions|find|activation] [--dir spool] [same flags]

flags:
  --alias NAME    filter by local alias (or name / Support ID)
  --name NAME     filter by name or local alias (same as <who>)
  --json          machine-readable output (every command)
  --utc           read and print times in UTC instead of local time
  --full          do not shorten long field values
  --all           timeline: show health/metrics samples inline instead of folding them
  --limit N       cap rows (incidents, top)
  --sev S         "incident", "warn,error" or "warn+" (at least warn)
  --kind G        glob over event kinds, comma-separated: 'session.*,rpc.*'

times: "2026-09-27 23:40", "23:40" (the latest one), "2h" (ago), ISO 8601, epoch ms.
config: DIRI_TELEMETRY_URL + DIRI_TELEMETRY_ADMIN_TOKEN, or ~/.config/diri-debug/config.json {"url","token"}.
aliases: ~/.config/diri-debug/aliases.json (or DIRI_DEBUG_ALIASES) {"D-XXXXXXXX":"friend"}.
`;

const BOOLEAN_FLAGS = new Set(["json", "utc", "full", "all", "help", "no-color", "color", "preexisting"]);

/**
 * @param {string[]} argv
 * @returns {{positional: string[], flags: Record<string, any>}}
 */
export function parseArgs(argv) {
  const positional = [];
  const flags = {};
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--") {
      positional.push(...argv.slice(i + 1));
      break;
    }
    if (arg === "-h") {
      flags.help = true;
    } else if (arg.startsWith("--")) {
      const eq = arg.indexOf("=");
      const name = arg.slice(2, eq === -1 ? undefined : eq);
      if (eq !== -1) flags[name] = arg.slice(eq + 1);
      else if (BOOLEAN_FLAGS.has(name)) flags[name] = true;
      else {
        const value = argv[i + 1];
        if (value === undefined) throw new Error(`--${name} needs a value`);
        flags[name] = value;
        i += 1;
      }
    } else {
      positional.push(arg);
    }
  }
  return { positional, flags };
}

/**
 * @typedef {{stdout: (s: string) => void, stderr: (s: string) => void, env: Record<string, string | undefined>,
 *   now?: number, fetch?: typeof fetch, isTTY?: boolean}} Io
 */

/**
 * @param {string[]} argv
 * @param {Io} io
 * @returns {Promise<number>} exit code
 */
export async function main(argv, io) {
  let parsed;
  try {
    parsed = parseArgs(argv);
  } catch (err) {
    io.stderr(`${err.message}\n`);
    return 2;
  }
  const { positional, flags } = parsed;
  const [command, ...rest] = positional;
  if (!command || flags.help || command === "help") {
    io.stdout(USAGE);
    return command || flags.help ? 0 : 2;
  }
  const ctx = {
    io,
    flags,
    now: io.now ?? Date.now(),
    color: flags.color || (!flags["no-color"] && !flags.json && io.isTTY && !io.env.NO_COLOR),
    out: (text) => io.stdout(text.endsWith("\n") ? text : `${text}\n`),
    json: (value) => io.stdout(`${JSON.stringify(value)}\n`),
  };
  try {
    if (command === "alias") {
      aliasCmd(ctx, rest);
      return 0;
    }
    ctx.aliases = loadAliases(io.env);
    if (command === "local") {
      const dir = flags.dir ?? defaultSpoolDir(io.env);
      const source = new LocalSource(dir, ctx.aliases);
      const [view = "timeline", ...args] = rest;
      const run = LOCAL_VIEWS[view];
      if (!run) throw new Error(`unknown local view "${view}" (timeline, incidents, top, health, sessions, find, activation)`);
      await run(ctx, source, args, true);
      return 0;
    }
    const run = COMMANDS[command];
    if (!run) {
      io.stderr(`unknown command "${command}"\n\n${USAGE}`);
      return 2;
    }
    const source = new RemoteSource(loadConfig(io.env), io.fetch, ctx.aliases);
    await run(ctx, source, rest, false);
    return 0;
  } catch (err) {
    io.stderr(`diri-debug: ${err.message}\n`);
    return 1;
  }
}

const opts = (ctx) => ({ utc: Boolean(ctx.flags.utc), color: ctx.color, full: Boolean(ctx.flags.full) });

function optionalWho(ctx, args) {
  return args[0] ?? ctx.flags.alias ?? ctx.flags.name ?? undefined;
}

function requireWho(ctx, args, command) {
  const who = optionalWho(ctx, args);
  if (!who) throw new Error(`${command} needs <who>: an alias, name, Support ID or install UUID`);
  return who;
}

function installLabel(i, aliases) {
  return `${displayName(i, aliases) ?? "-"} (${i.support_id ?? "?"})`;
}

function aliasCmd(ctx, args) {
  const [sub = "list", ...rest] = args;
  switch (sub) {
    case "list": {
      const aliases = loadAliases(ctx.io.env);
      if (ctx.flags.json) return ctx.json({ aliases });
      const entries = Object.entries(aliases).sort(([a], [b]) => a.localeCompare(b));
      if (entries.length === 0) return ctx.out("(no aliases)");
      ctx.out(entries.map(([sid, name]) => `${sid.padEnd(10)}  ${name}`).join("\n"));
      return;
    }
    case "set": {
      if (rest.length < 2) throw new Error("usage: diri-debug alias set <support id> <name>");
      const result = setAlias(ctx.io.env, rest[0], rest.slice(1).join(" "));
      if (ctx.flags.json) return ctx.json(result);
      ctx.out(`${result.support_id} → ${result.alias}`);
      return;
    }
    case "rm": {
      if (!rest[0]) throw new Error("usage: diri-debug alias rm <support id | name>");
      const result = removeAlias(ctx.io.env, rest.join(" "));
      if (ctx.flags.json) return ctx.json(result);
      ctx.out(`removed ${result.support_id} (${result.alias})`);
      return;
    }
    default:
      throw new Error(`unknown alias subcommand "${sub}" (list, set, rm)`);
  }
}

async function whoCmd(ctx, source, args) {
  const query = optionalWho(ctx, args) ?? "";
  const installs = await source.who(query);
  if (ctx.flags.json) return ctx.json({ installs });
  if (installs.length === 0) return ctx.out(`no installs match "${query}"`);
  const lines = installs.map(
    (i) =>
      `${String(i.support_id).padEnd(10)}  ${String(displayName(i, ctx.aliases) ?? "-").padEnd(16)}  ${String(i.app_version ?? "-").padEnd(8)}  ${[i.os, i.os_version, i.arch].filter(Boolean).join(" ").padEnd(18)}  last ${ago(i.last_seen, ctx.now).padEnd(10)}  first ${formatStamp(i.first_seen, opts(ctx))}  ${i.install}`,
  );
  ctx.out(lines.join("\n"));
}

function incidentFilters(ctx, install, window) {
  const { flags } = ctx;
  const sev = flags.sev && /^(error|incident)$/.test(flags.sev) ? flags.sev : undefined;
  return {
    install,
    kind: flags.kind && !flags.kind.includes(",") ? flags.kind : undefined,
    sev,
    version: flags.version,
    session: flags.session,
    conv: flags.conv,
    since: Math.floor(window.since),
    until: Math.ceil(window.until),
    limit: flags.limit ? Number(flags.limit) : undefined,
  };
}

function incidentAsRecord(row) {
  return { t: row.t, seq: row.seq, p: row.proc ?? "?", pid: row.pid ?? "", k: row.kind, s: row.sev, f: row.fields ?? {} };
}

async function incidentsCmd(ctx, source, args, local) {
  const window = resolveWindow(ctx.flags, ctx.now, "7d");
  const who = optionalWho(ctx, args);
  const install = who && !local ? await source.resolve(who) : null;
  let rows = await source.incidents(incidentFilters(ctx, install?.install, window));
  // Filters the API cannot express (severity ranges, kind lists) apply here.
  const sev = severityMatcher(ctx.flags.sev);
  const kind = globMatcher(ctx.flags.kind);
  rows = rows.filter((r) => sev(r.sev) && kind(r.kind));
  if (ctx.flags.json) return ctx.json({ install: install ?? null, since: window.since, until: window.until, incidents: rows });
  const header = install ? `${installLabel(install, ctx.aliases)} ${install.app_version ?? ""}`.trim() : local ? "this Mac" : "all installs";
  ctx.out(`${header}: ${rows.length} errors/incidents, ${formatStamp(window.since, opts(ctx))} → ${formatStamp(window.until, opts(ctx))}`);
  const cross = !install && !local;
  for (const row of rows) {
    const whoCol = cross ? `${String(row.support_id ?? row.install.slice(0, 8)).padEnd(10)} ${String(displayName(row, ctx.aliases) ?? "-").padEnd(12)} ` : "";
    const version = cross && row.app_version ? ` v=${row.app_version}` : "";
    ctx.out(`${whoCol}${formatRecord(incidentAsRecord(row), opts(ctx))}${version}`);
  }
  if (rows.length && !ctx.flags.json) {
    const latest = rows[0];
    const target = install ? who : (latest.support_id ?? latest.install);
    ctx.out(`\nnext: diri-debug ${local ? "local timeline" : `timeline ${target}`} --around "${formatStamp(latest.t, opts(ctx))}" --window 20m`);
  }
}

async function topCmd(ctx, source, args, local) {
  const window = resolveWindow(ctx.flags, ctx.now, "7d");
  const filters = incidentFilters(ctx, undefined, window);
  const who = optionalWho(ctx, args);
  if (who && !local) filters.install = (await source.resolve(who)).install;
  const groups = await source.summary(filters);
  if (ctx.flags.json) return ctx.json({ since: window.since, until: window.until, groups });
  if (groups.length === 0) return ctx.out("no errors or incidents in this window");
  ctx.out(`count  installs  sev       last seen    first seen   versions         signature`);
  for (const g of groups) {
    ctx.out(
      `${String(g.count).padStart(5)}  ${String(g.installs).padStart(8)}  ${String(g.sev).padEnd(8)}  ${ago(g.last_t, ctx.now).padEnd(11)}  ${ago(g.first_t, ctx.now).padEnd(11)}  ${(g.versions ?? []).join(",").padEnd(15)}  ${g.signature}`,
    );
  }
}

async function timelineCmd(ctx, source, args, local) {
  const window = resolveWindow(ctx.flags, ctx.now, "1h");
  const install = local ? await source.resolve() : await source.resolve(requireWho(ctx, args, "timeline"));
  const { records, batches, bad } = await source.records(install.install, window.since, window.until);
  const filtered = filterRecords(records, {
    session: ctx.flags.session,
    conv: ctx.flags.conv,
    kind: ctx.flags.kind,
    sev: ctx.flags.sev,
    proc: ctx.flags.proc,
  });
  const periodic = ctx.flags.all || ctx.flags.kind ? [] : filtered.filter(isPeriodic);
  const shown = ctx.flags.all || ctx.flags.kind ? filtered : filtered.filter((r) => !isPeriodic(r));
  const health = analyze(periodic.length ? periodic : records.filter(isPeriodic));
  if (ctx.flags.json) {
    return ctx.json({ install, since: window.since, until: window.until, batches, bad_lines: bad, records: shown, health: summarizeHealth(health) });
  }
  const incidents = shown.filter(isIncident).length;
  ctx.out(
    `${installLabel(install, ctx.aliases)}  ${formatStamp(window.since, opts(ctx))} → ${formatStamp(window.until, opts(ctx))} ${ctx.flags.utc ? "UTC" : "local"}  ${shown.length} records (${incidents} errors/incidents) from ${batches} ${local ? "spool files" : "batches"}${bad ? `, ${bad} unreadable lines` : ""}`,
  );
  ctx.out(LEGEND);
  for (const r of shown) ctx.out(formatRecord(r, opts(ctx)));
  if (health.length) {
    ctx.out(`\nhealth/metrics (${periodic.length || "no"} samples folded; --all shows them, \`health\` plots them):`);
    for (const line of summarizeHealth(health)) ctx.out(`  ${line}`);
  }
}

async function healthCmd(ctx, source, args, local) {
  const window = resolveWindow(ctx.flags, ctx.now, "24h");
  const install = local ? await source.resolve() : await source.resolve(requireWho(ctx, args, "health"));
  const { records } = await source.records(install.install, window.since, window.until);
  const procs = analyze(filterRecords(records.filter(isPeriodic), { proc: ctx.flags.proc }));
  if (ctx.flags.json) return ctx.json({ install, since: window.since, until: window.until, processes: procs });
  ctx.out(`${installLabel(install, ctx.aliases)}  ${formatStamp(window.since, opts(ctx))} → ${formatStamp(window.until, opts(ctx))}  (each process instance is p:pid; a restart starts a new one)\n`);
  ctx.out(renderHealth(procs, opts(ctx)));
}

function groupSessions(rows) {
  const bySession = new Map();
  for (const row of rows) {
    const s = bySession.get(row.session) ?? { session: row.session, agent: row.agent, first_t: row.first_t, last_t: row.last_t, convs: [] };
    s.agent ??= row.agent;
    s.first_t = Math.min(s.first_t, row.first_t);
    s.last_t = Math.max(s.last_t, row.last_t);
    if (row.conv) s.convs.push({ conv: row.conv, first_t: row.first_t, last_t: row.last_t });
    bySession.set(row.session, s);
  }
  return [...bySession.values()].sort((a, b) => b.last_t - a.last_t);
}

async function sessionsCmd(ctx, source, args, local) {
  const install = local ? await source.resolve() : await source.resolve(requireWho(ctx, args, "sessions"));
  const sessions = groupSessions(await source.sessions(install.install));
  if (ctx.flags.json) return ctx.json({ install, sessions });
  ctx.out(`${installLabel(install, ctx.aliases)}: ${sessions.length} sessions`);
  for (const s of sessions) {
    ctx.out(`${s.session.padEnd(18)} ${String(s.agent ?? "-").padEnd(12)} ${formatStamp(s.first_t, opts(ctx))} → ${formatStamp(s.last_t, opts(ctx))} (${formatDuration(s.last_t - s.first_t)})`);
    for (const c of s.convs.sort((a, b) => a.first_t - b.first_t)) {
      ctx.out(`    conv ${c.conv}  ${formatStamp(c.first_t, opts(ctx))} → ${formatStamp(c.last_t, opts(ctx))}`);
    }
  }
}

async function findCmd(ctx, source, args, local) {
  const id = args[0];
  if (!id) throw new Error("find needs a session id or conversation UUID");
  let matches = await source.find(id);
  const whoFilter = ctx.flags.alias ?? ctx.flags.name;
  if (whoFilter) {
    const q = whoFilter.toLowerCase();
    matches = matches.filter((m) => {
      const label = displayName(m, ctx.aliases)?.toLowerCase() ?? "";
      return label.includes(q) || (m.name?.toLowerCase().includes(q) ?? false) || (m.support_id?.toLowerCase() === q);
    });
  }
  if (ctx.flags.json) return ctx.json({ id, matches });
  if (matches.length === 0) return ctx.out(`nothing seen with session or conversation "${id}" in the last 30 days`);
  for (const m of matches) {
    ctx.out(
      `${installLabel(m, ctx.aliases)} ${m.install}  session ${m.session}${m.conv ? ` conv ${m.conv}` : ""}  ${m.agent ?? ""}  ${formatStamp(m.first_t, opts(ctx))} → ${formatStamp(m.last_t, opts(ctx))}`,
    );
  }
  const m = matches[0];
  ctx.out(`\nnext: diri-debug ${local ? "local timeline" : `timeline ${m.support_id}`} --session ${m.session} --since "${formatStamp(m.first_t - 5 * 60_000, opts(ctx))}" --until "${formatStamp(m.last_t + 5 * 60_000, opts(ctx))}"`);
}

async function rawCmd(ctx, source, args) {
  if (!args[0]) throw new Error("raw needs a batch key (v1/<install>/<day>/<file>.ndjson.gz)");
  const text = await source.rawBatch(args[0]);
  ctx.io.stdout(text.endsWith("\n") ? text : `${text}\n`);
}

/** R2 usage this month against the Worker's spend caps. */
async function budgetCmd(ctx, source) {
  if (!(source instanceof RemoteSource)) throw new Error("budget needs the Worker (not --local)");
  const u = await source.get("/v1/admin/budget");
  if (ctx.flags.json) return ctx.json(u);
  const pct = (v, c) => (c > 0 ? `${((100 * v) / c).toFixed(1)}%` : "-");
  const gb = (b) => `${(b / 1e9).toFixed(2)} GB`;
  ctx.out(`R2 budget ${u.month} (caps are 90% of the free tier; over a cap, ingest returns 429)`);
  ctx.out(`  writes   ${u.puts} / ${u.caps.puts}  ${pct(u.puts, u.caps.puts)}`);
  ctx.out(`  reads    ${u.gets} / ${u.caps.gets}  ${pct(u.gets, u.caps.gets)}`);
  ctx.out(`  stored   ${gb(u.bytes)} / ${gb(u.caps.bytes)}  ${pct(u.bytes, u.caps.bytes)}`);
}

/** The activation funnel of installs whose first launch is in the window. */
async function funnelCmd(ctx, source) {
  if (!(source instanceof RemoteSource)) throw new Error("funnel needs the Worker; `diri-debug local activation` shows this Mac");
  const window = resolveWindow(ctx.flags, ctx.now, "7d");
  const body = await source.get("/v1/admin/funnel", {
    since: Math.floor(window.since),
    until: Math.ceil(window.until),
    version: ctx.flags.version,
  });
  if (ctx.flags.json) return ctx.json(body);
  const cohort = ctx.flags.preexisting ? "preexisting" : "new";
  const funnel = body[cohort];
  const version = body.version ? ` v${body.version}` : "";
  ctx.out(
    `${cohort === "new" ? "new" : "preexisting (upgraded)"} installs first launched ${formatStamp(body.since, opts(ctx))} → ${formatStamp(body.until, opts(ctx))}${version}: ${funnel.installs}`,
  );
  if (funnel.installs === 0) ctx.out("(no installs in this cohort)");
  else for (const line of renderFunnel(funnel)) ctx.out(line);
  if (cohort === "new") {
    ctx.out(`\n${body.preexisting.installs} preexisting installs in the window are left out (--preexisting shows them).`);
  }
  if (body.truncated) ctx.out("warning: the cohort was truncated; narrow the window.");
  ctx.out("median: time from first launch. returned: launched again on a later day (retention, not a next step).");
}

/** Feature tips and welcome choices, counted in installs. */
async function tipsCmd(ctx, source) {
  if (!(source instanceof RemoteSource)) throw new Error("tips needs the Worker (not --local)");
  const window = resolveWindow(ctx.flags, ctx.now, "7d");
  const body = await source.get("/v1/admin/marks", { since: Math.floor(window.since), until: Math.ceil(window.until) });
  if (ctx.flags.json) return ctx.json(body);
  ctx.out(`installs, first time in ${formatStamp(body.since, opts(ctx))} → ${formatStamp(body.until, opts(ctx))}`);
  const lines = renderMarks(body.marks);
  if (lines.length === 0) return ctx.out("(no tips or welcome choices in the window)");
  for (const line of lines) ctx.out(line);
  ctx.out("\ndid it: used the feature after seeing its tip. knew: used it before the tip ever showed.");
}

/** This Mac's activation markers and the matching spool events. */
async function activationCmd(ctx, source) {
  const state = readActivation(source.dir);
  const steps = activationSteps(state, source.allRecords().records);
  if (ctx.flags.json) return ctx.json({ ...state, steps });
  for (const line of renderActivation(state, steps, opts(ctx))) ctx.out(line);
}

const COMMANDS = {
  funnel: funnelCmd,
  tips: tipsCmd,
  budget: budgetCmd,
  who: whoCmd,
  incidents: incidentsCmd,
  top: topCmd,
  timeline: timelineCmd,
  health: healthCmd,
  sessions: sessionsCmd,
  find: findCmd,
  raw: rawCmd,
};

const LOCAL_VIEWS = {
  timeline: timelineCmd,
  incidents: incidentsCmd,
  top: topCmd,
  health: healthCmd,
  sessions: sessionsCmd,
  find: findCmd,
  activation: activationCmd,
  funnel: activationCmd,
};

