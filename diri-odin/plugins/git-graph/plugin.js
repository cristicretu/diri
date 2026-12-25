// Git graph: the project's commits as a graph, newest first. Only the rows in view are drawn, so a
// long history costs no more than a short one.
"use strict";

const { draw, ui, git, nav } = diri;

const ROW = 32;
const PAD = 20;
const LANE = 16;
const LANES_SHOWN = 10;
const FOOTER = 64;
const LIMITS = [300, 1000];

let commits = [];
let rows = [];
let lanes = 1;
let limit = LIMITS[0];
let status = null; // { branch, dirty, cwd }; null: not a repository
let loaded = false;
let selected = "";
let area = { y: 0, h: 0, top: 0 }; // the list, for the keyboard

async function load() {
  const [st, log] = await Promise.all([git.status(), git.log({ limit })]);
  status = st;
  commits = log;
  ({ rows, lanes } = layout(log));
  if (!log.some((c) => c.sha === selected)) selected = log.length ? log[0].sha : "";
  loaded = true;
}

// Which lane each commit sits in, and the lines through its row. A lane waits for one commit, the next
// parent on its line of history.
function layout(list) {
  const waits = []; // per lane: the commit it leads to, null when free
  const colors = [];
  let nextColor = 0;
  let most = 1;

  const take = (sha) => {
    let lane = waits.indexOf(null);
    if (lane < 0) lane = waits.length;
    waits[lane] = sha;
    colors[lane] = nextColor++ % 8;
    return lane;
  };

  const out = list.map((c) => {
    let lane = waits.indexOf(c.sha);
    const fromAbove = lane >= 0;
    if (!fromAbove) lane = take(c.sha);
    const color = colors[lane];
    const lines = []; // from x lane to x lane; half: "top", "bottom" or "all" of the row
    if (fromAbove) lines.push({ from: lane, to: lane, half: "top", color });

    for (let l = 0; l < waits.length; l++) {
      if (l === lane || waits[l] === null) continue;
      if (waits[l] === c.sha) {
        lines.push({ from: l, to: lane, half: "top", color: colors[l] }); // a branch that started here
        waits[l] = null;
      } else {
        lines.push({ from: l, to: l, half: "all", color: colors[l] });
      }
    }

    waits[lane] = c.parents.length ? c.parents[0] : null;
    if (c.parents.length) lines.push({ from: lane, to: lane, half: "bottom", color });
    for (const parent of c.parents.slice(1)) {
      let to = waits.indexOf(parent);
      if (to < 0) to = take(parent);
      lines.push({ from: lane, to, half: "bottom", color: colors[to] });
    }

    while (waits.length && waits[waits.length - 1] === null) waits.pop();
    most = Math.max(most, waits.length, lane + 1);
    return { commit: c, lane, color, lines };
  });
  return { rows: out, lanes: Math.min(most, LANES_SHOWN) };
}

function age(time) {
  const min = Math.floor((Date.now() - time) / 60000);
  if (min < 1) return "now";
  if (min < 60) return `${min}m`;
  if (min < 60 * 24) return `${Math.floor(min / 60)}h`;
  const days = Math.floor(min / (60 * 24));
  if (days < 30) return `${days}d`;
  return days < 365 ? `${Math.floor(days / 30)}mo` : `${Math.floor(days / 365)}y`;
}

const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

// "Dec 3, 9:14 AM" this year and "Dec 3, 2025" before, as Diri says when a message was sent
function when(time) {
  const d = new Date(time);
  const day = `${MONTHS[d.getMonth()]} ${d.getDate()}`;
  if (d.getFullYear() !== new Date().getFullYear()) return `${day}, ${d.getFullYear()}`;
  const h = d.getHours();
  return `${day}, ${h % 12 || 12}:${String(d.getMinutes()).padStart(2, "0")} ${h < 12 ? "AM" : "PM"}`;
}

const matches = (c, q) => [c.subject, c.author, c.sha, ...c.refs].some((s) => s.toLowerCase().includes(q));

const openCommit = (sha) => nav.openDiff(sha).catch((e) => console.error(e));

function graph(row, x, y) {
  const at = (lane) => x + Math.min(lane, LANES_SHOWN - 1) * LANE;
  const mid = y + ROW / 2;
  for (const l of row.lines) {
    const from = at(l.from);
    const to = at(l.to);
    const top = l.half === "bottom" ? mid : y;
    const bottom = l.half === "top" ? mid : y + ROW;
    const color = `series-${l.color}`;
    if (from === to) draw.line(from, top, to, bottom, 1.75, color);
    else draw.curve(from, top, from, (top + bottom) / 2, to, (top + bottom) / 2, to, bottom, 1.75, color);
  }
  const color = `series-${row.color}`;
  const merge = row.commit.parents.length > 1;
  const r = merge ? 4.5 : 4;
  draw.rect(at(row.lane) - r, mid - r, r * 2, r * 2, merge ? "bg" : color, r, color, merge ? 1.75 : 0);
}

function refs(c, x, y) {
  for (const ref of c.refs.slice(0, 3)) {
    const here = ref.startsWith("HEAD -> ");
    const name = here ? ref.slice(8) : ref.replace(/^tag: /, "");
    x += ui.pill(name, x, y + 6.5, 19, here ? "info" : "neutral") + 6;
  }
  return x;
}

globalThis.plugin = {
  init() {
    for (const name of ["git", "project", "shown"]) diri.on(name, load);
    return load();
  },

  // What the agent in the pane beside it is told.
  paneContext() {
    if (!status) return "";
    const c = commits.find((it) => it.sha === selected);
    return `Git graph of ${status.cwd}, on branch ${status.branch}.` + (c ? ` Selected commit: ${c.short} by ${c.author}, "${c.subject}".` : "");
  },

  key(e) {
    const i = rows.findIndex((r) => r.commit.sha === selected);
    if (e.key === "Enter" && i >= 0) openCommit(selected);
    const to = { ArrowUp: i - 1, ArrowDown: i + 1, PageUp: i - 10, PageDown: i + 10, Home: 0, End: rows.length - 1 }[e.key];
    if (to === undefined || !rows.length) return;
    const next = Math.max(0, Math.min(rows.length - 1, to));
    selected = rows[next].commit.sha;
    if (next * ROW < area.y) ui.scrollTo(next * ROW);
    else if ((next + 1) * ROW > area.y + area.h) ui.scrollTo((next + 1) * ROW - area.h);
  },

  render({ w, h }) {
    if (!loaded) return;
    if (!commits.length) {
      draw.text("No commits in this folder", 0, h * 0.42, w, 14, "muted", "regular", "center");
      return;
    }

    const width = w - PAD * 2;
    const right = w - PAD;
    const q = ui.input("filter", "Filter commits", PAD, 14, Math.min(300, width), 30).value.trim().toLowerCase();
    if (status && width > 460) {
      const dirty = status.dirty === 1 ? ", 1 changed file" : status.dirty ? `, ${status.dirty} changed files` : "";
      draw.text(status.branch + dirty, PAD + 316, 20, width - 316, 12.5, "secondary", "regular", "right");
    }

    const list = q ? rows.filter((r) => matches(r.commit, q)) : rows;
    const top = 56;
    const listH = Math.max(0, h - top - FOOTER);
    const y = ui.scroll(PAD, top, width, listH, list.length * ROW);
    area = { y, h: listH };
    draw.clipPush(PAD, top, width, listH);
    if (!list.length) draw.text("No matches", PAD + 10, top + 8, width, 13, "muted");

    const first = Math.floor(y / ROW);
    const last = Math.min(list.length, Math.ceil((y + listH) / ROW));
    const rail = q ? 0 : lanes * LANE + 6; // the lines mean nothing between commits picked by a filter
    const showSha = width > 420;
    const showAuthor = width > 560;
    for (let i = first; i < last; i++) {
      const row = list[i];
      const c = row.commit;
      const ry = top + i * ROW - y;
      if (ui.row(c.sha, PAD, ry, width, ROW, c.sha === selected) & 1) selected = c.sha;
      if (!q) graph(row, PAD + 14, ry);

      let rx = right - 10;
      if (showSha) {
        draw.text(c.short, rx - 62, ry + 7.5, 62, 11.5, "muted", "mono", "right");
        rx -= 74;
      }
      draw.text(age(c.time), rx - 32, ry + 7.5, 32, 11.5, "muted", "tabular", "right");
      rx -= 44;
      if (showAuthor) {
        draw.text(c.author, rx - 110, ry + 7.5, 110, 11.5, "muted", "regular", "right");
        rx -= 122;
      }
      const x = refs(c, PAD + 10 + rail, ry);
      if (rx - x > 24) draw.text(c.subject, x, ry + 6.5, rx - x, 13);
    }
    draw.clipPop();

    // Near the end of a long history: get the rest of it.
    if (last === rows.length && commits.length === limit && limit < LIMITS[1]) {
      limit = LIMITS[1];
      load();
    }

    const c = commits.find((it) => it.sha === selected);
    const fy = h - FOOTER;
    ui.divider(PAD, fy, width);
    const label = "Open changes";
    const bw = draw.textMeasure(label, 13) + 32;
    draw.text(c.subject, PAD, fy + 12, width - bw - 20, 13, "text", "medium");
    const made = `${c.author}, ${when(c.time)}`;
    const full = `${c.short} by ${made}`;
    const room = width - bw - 20;
    draw.text(draw.textMeasure(full, 12) <= room ? full : made, PAD, fy + 33, room, 12, "muted");
    if (ui.button("open", label, right - bw, fy + 16, bw, 32, "secondary")) openCommit(selected);
  },
};
