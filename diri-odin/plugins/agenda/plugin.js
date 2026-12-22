// Today's agenda: a short list, with things from Diri that can go on it.
"use strict";

const { draw, ui, nav, storage } = diri;

const ROW = 38;
const DAY = 24 * 60 * 60 * 1000;
const ICONS = { thread: "message-chat-circle", event: "bell-01", note: "file-06" };

let items = []; // { id, title, done, link: { kind, id } | null }
let tab = "open";
let threads = [];
let events = [];
let notes = [];

const save = () => storage.set("items", items);

const add = (title, link = null) => {
  items.unshift({ id: `${Date.now()}-${items.length}`, title: title.slice(0, 200), done: false, link });
  save();
};

const open = (link) => {
  const go = link.kind === "note" ? nav.openNote(link.id) : nav.openThread(link.id);
  go.catch((e) => console.error(e)); // it was deleted since
};

// What is going on in Diri and isn't on the list yet, newest first.
function suggestions() {
  const listed = new Set(items.filter((it) => it.link).map((it) => it.link.id));
  const recent = (list, days) => list.filter((it) => (it.updated ?? it.time) > Date.now() - days * DAY);
  const newest = (list) => [...list].sort((a, b) => b.updated - a.updated);
  return [
    ...recent(events, 1).slice(0, 4).map((e) => ({ id: e.id, title: e.summary || e.type, from: e.source, kind: "event", link: e.threadId ? { kind: "thread", id: e.threadId } : null })),
    ...newest(recent(threads, 2)).slice(0, 5).map((t) => ({ id: t.id, title: t.title, from: t.running ? "Working" : "", kind: "thread", link: { kind: "thread", id: t.id } })),
    ...newest(recent(notes, 7)).slice(0, 3).map((n) => ({ id: n.id, title: n.title, from: "", kind: "note", link: { kind: "note", id: n.id } })),
  ].filter((s) => s.title && !listed.has(s.link ? s.link.id : s.id));
}

function item(it, x, y, w) {
  const pressed = ui.row(`item ${it.id}`, x, y, w, ROW, false);
  if (ui.checkbox(`done ${it.id}`, "", x + 12, y + 11, it.done)) {
    it.done = !it.done;
    save();
  }
  let right = x + w - 12;
  if (pressed & 2) {
    if (ui.hit(`remove ${it.id}`, right - 20, y + 7, 28, 24)) {
      items = items.filter((other) => other !== it);
      save();
    }
    draw.icon(right - 13, y + 12, 14, "x-close", ui.hovered(`remove ${it.id}`) ? "text" : "muted");
    right -= 32;
  }
  let left = x + 40;
  if (it.link) {
    draw.icon(left, y + 11.5, 15, ICONS[it.link.kind], "muted");
    left += 24;
  }
  draw.text(it.title, left, y + 9, right - left, 13.5, it.done ? "muted" : "text");
  if (pressed & 1 && it.link) open(it.link);
}

function suggestion(s, x, y, w) {
  const row = ui.row(`from ${s.id}`, x, y, w, ROW, false);
  draw.icon(x + 12, y + 11.5, 15, ICONS[s.kind], "muted");
  let right = x + w - 12;
  if (row & 2) {
    const bw = draw.textMeasure("Add", 13) + 24;
    if (ui.button(`add ${s.id}`, "Add", right - bw + 5, y + 6, bw, 26, "secondary")) add(s.title, s.link);
    right -= bw + 6;
  } else if (s.from) {
    draw.text(s.from, right - 100, y + 10, 100, 12, "muted", "regular", "right");
    right -= draw.textMeasure(s.from, 12) + 12;
  }
  draw.text(s.title, x + 40, y + 9, right - x - 40, 13.5);
  if (row & 1 && s.link) open(s.link);
}

globalThis.plugin = {
  async init() {
    const keep = (list, set) => async () => set(await list());
    const read = {
      threads: keep(diri.threads.list, (v) => (threads = v)),
      events: keep(diri.events.list, (v) => (events = v)),
      notes: keep(diri.notes.list, (v) => (notes = v)),
    };
    for (const name of Object.keys(read)) {
      diri.on(name, read[name]);
      read[name]();
    }
    items = (await storage.get("items")) ?? [];
  },

  // What the agent in the pane beside it is told.
  paneContext() {
    const left = items.filter((it) => !it.done);
    return left.length ? `On today's agenda:\n${left.slice(0, 20).map((it) => `- ${it.title}`).join("\n")}` : "";
  },

  render({ w, h }) {
    const width = Math.min(680, w - 40);
    const x = Math.round((w - width) / 2);

    const bw = draw.textMeasure("Add", 13) + 32;
    const field = ui.input("new", "Add a task", x, 20, width - bw - 8, 34);
    const title = field.value.trim();
    if (ui.button("add", "Add", x + width - bw, 20, bw, 34, "primary", !title) || (field.submitted && title)) {
      add(title);
      ui.setInput("new", "");
    }

    let tx = x;
    for (const [id, label] of [["open", "Open"], ["done", "Done"]]) {
      const tw = draw.textMeasure(label, 12.5) + 24;
      if (ui.tab(id, label, tx, 68, tw, 26, tab === id)) tab = id;
      tx += tw + 4;
    }

    const shown = items.filter((it) => it.done === (tab === "done"));
    const more = tab === "open" ? suggestions() : [];
    const top = 104;
    const height = h - top;
    const content = Math.max(1, shown.length) * ROW + (more.length ? 52 + more.length * ROW : 0) + 20;
    let y = top - ui.scroll(x, top, width, height, content);
    draw.clipPush(x, top, width, height);
    const inView = () => y + ROW > top && y < h;

    if (!shown.length) draw.text(tab === "done" ? "Nothing done yet" : "Nothing planned", x + 12, y + 9, width - 12, 13.5, "muted");
    for (const it of shown) {
      if (inView()) item(it, x, y, width);
      y += ROW;
    }
    if (!shown.length) y += ROW;

    if (more.length) {
      draw.text("From Diri", x + 12, y + 24, width, 12.5, "secondary", "medium");
      y += 52;
      for (const s of more) {
        if (inView()) suggestion(s, x, y, width);
        y += ROW;
      }
    }
    draw.clipPop();
  },
};
