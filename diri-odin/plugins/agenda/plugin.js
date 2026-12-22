// Today's Agenda — First-party Diri plugin (QuickJS-NG, 100% native Odin GPU UI)
// Links daily tasks directly to Diri conversations, Slack/GitHub events, notes, and schedules.

(function () {
  "use strict";

  const state = {
    tab: "open", // "all" | "open" | "linked" | "done"
    items: [],
    threads: [],
    events: [],
    notes: [],
    schedules: [],
    selectedId: "",
    lastSyncMs: 0,
    draftClearNonce: 0,
  };

  function loadSaved() {
    try {
      const raw = diri.storage.get("items_v1", "global");
      if (Array.isArray(raw)) {
        state.items = raw;
      } else if (typeof raw === "string" && raw.length > 0) {
        const parsed = JSON.parse(raw);
        if (Array.isArray(parsed)) state.items = parsed;
      }
    } catch (_) {
      state.items = [];
    }
  }

  function saveItems() {
    try {
      diri.storage.set("items_v1", JSON.stringify(state.items), "global");
    } catch (_) {}
  }

  function refreshSources() {
    try { state.threads = diri.threads.list({}) || []; } catch (_) { state.threads = []; }
    try { state.events = diri.events.list({}) || []; } catch (_) { state.events = []; }
    try { state.notes = diri.notes.list() || []; } catch (_) { state.notes = []; }
    try { state.schedules = diri.schedules.list() || []; } catch (_) { state.schedules = []; }
    state.lastSyncMs = Date.now();
  }

  function addItem(title, linkKind, linkId, linkLabel) {
    const clean = String(title || "").trim();
    if (!clean) return;
    // Avoid duplicating an identical linked source
    if (linkKind && linkId) {
      for (let i = 0; i < state.items.length; i++) {
        if (state.items[i].linkKind === linkKind && state.items[i].linkId === linkId) {
          state.items[i].done = false;
          saveItems();
          return;
        }
      }
    }
    state.items.unshift({
      id: "t_" + Date.now() + "_" + Math.floor(Math.random() * 10000),
      title: clean.slice(0, 140),
      done: false,
      linkKind: linkKind || "",
      linkId: linkId || "",
      linkLabel: linkLabel || "",
      createdAt: Date.now(),
    });
    saveItems();
  }

  function openLink(item) {
    if (!item || !item.linkKind || !item.linkId) return;
    try {
      if (item.linkKind === "thread") diri.nav.openThread(item.linkId);
      else if (item.linkKind === "note") diri.nav.openNote(item.linkId);
      else if (item.linkKind === "url") diri.nav.openUrl(item.linkId);
    } catch (_) {}
  }

  function filteredItems() {
    return state.items.filter((it) => {
      if (state.tab === "open") return !it.done;
      if (state.tab === "done") return !!it.done;
      if (state.tab === "linked") return !!it.linkKind;
      return true;
    });
  }

  function hasLinked(kind, id) {
    for (let i = 0; i < state.items.length; i++) {
      if (state.items[i].linkKind === kind && state.items[i].linkId === id) return true;
    }
    return false;
  }

  function buildSuggestions() {
    const out = [];
    for (let i = 0; i < Math.min(state.events.length, 6); i++) {
      const ev = state.events[i];
      const lk = ev.thread_id ? "thread" : "";
      const lid = ev.thread_id || ev.id || "";
      if (lid && hasLinked(lk || "event", lid)) continue;
      out.push({
        kind: lk || "event",
        id: lid,
        badge: ev.source || "Event",
        title: ev.summary || ev.event_type || "Incoming event",
        tone: 1,
      });
    }
    for (let i = 0; i < Math.min(state.threads.length, 6); i++) {
      const th = state.threads[i];
      if (!th.id || hasLinked("thread", th.id)) continue;
      out.push({
        kind: "thread",
        id: th.id,
        badge: th.running ? "Running" : "Conversation",
        title: th.title || "Untitled conversation",
        tone: th.running ? 2 : 0,
      });
    }
    for (let i = 0; i < Math.min(state.notes.length, 4); i++) {
      const nt = state.notes[i];
      if (!nt.id || hasLinked("note", nt.id)) continue;
      out.push({
        kind: "note",
        id: nt.id,
        badge: "Note",
        title: nt.title || "Untitled note",
        tone: 0,
      });
    }
    return out;
  }

  globalThis.plugin = {
    init: function () {
      loadSaved();
      refreshSources();
    },

    paneContext: function () {
      const open = state.items.filter((x) => !x.done).slice(0, 8);
      if (open.length === 0) return "Today's agenda has no open items.";
      return "Open agenda items:\n" + open.map((x) => "- " + x.title + (x.linkLabel ? " [" + x.linkLabel + "]" : "")).join("\n");
    },

    render: function (ctx) {
      const w = ctx.w;
      const h = ctx.h;
      const pad = 28;
      const colW = Math.min(720, Math.max(320, w - pad * 2));
      const x0 = Math.floor((w - colW) * 0.5);

      const cText = diri.theme.color(diri.theme.TEXT);
      const cSec = diri.theme.color(diri.theme.TEXT_SECONDARY);
      const cMuted = diri.theme.color(diri.theme.TEXT_MUTED);

      // Compact toolbar row (tab title lives in Diri's native pane header)
      let y = 18;
      const tabs = [
        { id: "open", label: "Open" },
        { id: "linked", label: "Linked" },
        { id: "done", label: "Done" },
        { id: "all", label: "All" },
      ];
      let tx = x0;
      for (let i = 0; i < tabs.length; i++) {
        const tw = Math.max(54, diri.draw.textMeasure(tabs[i].label, 12.5, 0) + 24);
        if (diri.ui.tab("tab_" + tabs[i].id, tabs[i].label, tx, y, tw, 26, state.tab === tabs[i].id)) {
          state.tab = tabs[i].id;
        }
        tx += tw + 4;
      }

      if (diri.ui.button("sync", "Refresh", x0 + colW - 72, y - 1, 72, 28, 2, 0)) {
        refreshSources();
      }
      const openCount = state.items.filter((x) => !x.done).length;
      if (openCount > 0 && colW >= 420) {
        const summary = openCount === 1 ? "1 open" : openCount + " open";
        diri.draw.text(summary, x0, y + 4, colW - 84, 12, cMuted, 4, 2);
      }
      y += 38;

      // Quick-add input + Add button
      const inputW = colW - 78;
      const inp = diri.ui.input("agenda_add", "Add a task for today…", x0, y, inputW, 34);
      const addClicked = diri.ui.button("agenda_add_btn", "Add", x0 + inputW + 8, y, 70, 34, 0, inp.value.trim().length === 0 ? 1 : 0);
      if ((inp.submitted || addClicked) && inp.value.trim().length > 0) {
        addItem(inp.value, "", "", "");
        diri.ui.clearInput("agenda_add");
      }
      y += 48;

      // Scrollable body
      const listTop = y;
      const listH = Math.max(120, h - listTop - 16);
      const items = filteredItems();
      const sug = buildSuggestions();
      const rowH = 42;
      const contentH = items.length * rowH + (sug.length > 0 ? 44 + sug.length * 40 : 0) + 32;
      const scrollY = diri.ui.scroll(x0, listTop, colW, listH, contentH);

      diri.draw.clipPush(x0 - 4, listTop, colW + 8, listH);
      let cy = listTop - scrollY;

      let pendingRemoveId = "";
      if (items.length === 0) {
        diri.draw.text(state.tab === "done" ? "No completed tasks" : "No tasks for today", x0, cy + 8, colW, 13, cMuted, 0, 0);
        cy += 34;
      }

      for (let i = 0; i < items.length; i++) {
        const it = items[i];
        if (cy + rowH >= listTop - 8 && cy <= listTop + listH + 8) {
          const rState = diri.ui.row("item_" + it.id, x0, cy, colW, rowH - 2, state.selectedId === it.id);
          const hovered = (rState & 2) !== 0;
          let handledChild = false;

          if (diri.ui.checkbox("chk_" + it.id, "", x0 + 10, cy + 12, it.done)) {
            it.done = !it.done;
            saveItems();
            handledChild = true;
          }

          let rightUsed = 10;
          if (hovered) {
            if (diri.ui.button("del_" + it.id, "Remove", x0 + colW - 68, cy + 7, 60, 24, 3, 0)) {
              pendingRemoveId = it.id;
              handledChild = true;
            }
            rightUsed += 66;
          }

          if (it.linkKind && it.linkLabel) {
            const lw = Math.min(148, Math.ceil(diri.draw.textMeasure(it.linkLabel, 13, 0)) + 26);
            const lx = x0 + colW - rightUsed - lw;
            if (diri.ui.button("open_" + it.id, it.linkLabel, lx, cy + 7, lw, 24, 2, 0)) {
              openLink(it);
              handledChild = true;
            }
            rightUsed += lw + 8;
          }

          diri.draw.text(
            it.title,
            x0 + 36,
            cy + 10,
            Math.max(80, colW - 44 - rightUsed),
            13.5,
            it.done ? cMuted : cText,
            0,
            0
          );

          if (!handledChild && (rState & 1) !== 0) {
            state.selectedId = it.id;
            if (it.linkKind) openLink(it);
          }
          diri.ui.divider(x0 + 36, cy + rowH - 1, colW - 36);
        }
        cy += rowH;
      }

      if (pendingRemoveId) {
        state.items = state.items.filter((x) => x.id !== pendingRemoveId);
        saveItems();
      }

      // Linked inbox suggestions (conversations, Slack/GitHub events, notes)
      if (sug.length > 0) {
        cy += 18;
        if (cy + 24 >= listTop && cy <= listTop + listH) {
          diri.draw.text("Link from Diri", x0, cy, colW, 12.5, cSec, 1, 0);
        }
        cy += 26;

        for (let i = 0; i < sug.length; i++) {
          const s = sug[i];
          const sh = 38;
          if (cy + sh >= listTop - 8 && cy <= listTop + listH + 8) {
            const rs = diri.ui.row("sug_" + i, x0, cy, colW, sh - 2, false);
            const pw = diri.ui.pill(s.badge, x0 + 8, cy + 8, 20, s.tone);
            const btnX = x0 + colW - 64;
            let added = false;
            if (diri.ui.button("pin_" + i, "Add", btnX, cy + 6, 56, 24, 2, 0)) {
              addItem(s.title, s.kind === "event" ? "" : s.kind, s.id, s.badge);
              added = true;
            }
            diri.draw.text(s.title, x0 + 16 + pw, cy + 9, Math.max(80, btnX - (x0 + 24 + pw)), 13, cText, 0, 0);
            if (!added && (rs & 1) !== 0 && s.kind === "thread") {
              try { diri.nav.openThread(s.id); } catch (_) {}
            }
          }
          cy += sh;
        }
      }

      diri.draw.clipPop();
    },
  };
})();
