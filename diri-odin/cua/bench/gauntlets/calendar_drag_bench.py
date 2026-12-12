#!/usr/bin/env python3
"""
Gauntlet 4: Calendar Time-Grid & Direct Drag Geometry Benchmark
(Google Calendar / Notion Calendar / FullCalendar / Apple Calendar style).

Exercises (enforcing `e.isTrusted === true` on all pointer/mouse drags!):
  1. Drag-to-create on empty time slots (`Tue 10:00` -> `Tue 11:30` = 90 min) + title modal.
  2. Drag-to-move across days & hours (`Design Review` -> `Thu 14:00`, preserving 90 min).
  3. Edge-drag-to-resize (`from_edge: "bottom", dy: 60` -> extends `Thu 14:00–15:30` to `16:30`).
  4. Modifier-drag duplicate (`mods: ["alt"]` -> Option-drag duplicates `Design Review` to `Fri 09:00`).
  5. Recurring-event drag modal (`Weekly Standup` dragged to `Mon 10:00` -> choose "This and following events").
"""

import argparse
import http.server
import json
import os
import pathlib
import re
import subprocess
import tempfile
import threading
import time

APP_HTML = r"""<!doctype html>
<html>
<head>
<meta charset="utf-8">
<title>CalBench — Direct-Manipulation Week Time-Grid</title>
<style>
  * { box-sizing: border-box; font-family: -apple-system, BlinkMacSystemFont, "Inter", sans-serif; user-select: none; }
  body { margin: 0; background: #0f1115; color: #e5e7eb; padding: 12px; }
  #topbar { display: flex; justify-content: space-between; align-items: center; margin-bottom: 8px; }
  #metrics { font-family: ui-monospace, monospace; font-size: 12px; color: #9ca3af; }
  #cal-wrap { display: grid; grid-template-columns: 56px repeat(5, 160px); border: 1px solid #2b3040; border-radius: 8px; overflow: hidden; background: #141821; width: 856px; }
  .day-hdr { padding: 6px 8px; background: #1c2130; border-bottom: 1px solid #2b3040; border-left: 1px solid #232838; font-size: 12px; font-weight: 600; text-align: center; }
  .time-col { display: flex; flex-direction: column; background: #12151e; }
  .time-lbl { height: 60px; font-size: 11px; color: #6b7280; padding: 2px 6px; border-bottom: 1px solid #1f2433; text-align: right; }
  .day-col { position: relative; height: 600px; border-left: 1px solid #232838; }
  .slot { position: absolute; left: 0; right: 0; height: 30px; border-bottom: 1px dashed #1e2331; }
  .slot:nth-child(2n) { border-bottom-style: solid; border-bottom-color: #262c3d; }
  .event-card { position: absolute; left: 4px; right: 4px; border-radius: 6px; background: #2563eb; color: #fff; padding: 4px 7px; font-size: 12px; cursor: grab; box-shadow: 0 2px 8px rgba(0,0,0,0.35); overflow: hidden; z-index: 5; }
  .event-card.recurring { background: #7c3aed; }
  .event-card .ev-time { font-size: 10px; opacity: 0.88; }
  .resize-handle { position: absolute; left: 0; right: 0; bottom: 0; height: 10px; cursor: ns-resize; background: rgba(255,255,255,0.18); }
  #ghost { display: none; position: fixed; pointer-events: none; background: rgba(59,130,246,0.35); border: 1px dashed #60a5fa; border-radius: 6px; z-index: 20; }
  .modal-bg { display: none; position: fixed; inset: 0; background: rgba(0,0,0,0.55); align-items: center; justify-content: center; z-index: 100; }
  .modal-bg.open { display: flex; }
  .modal { background: #1b202d; border: 1px solid #333b50; border-radius: 10px; padding: 16px; width: 320px; display: flex; flex-direction: column; gap: 10px; }
  .modal h3 { margin: 0; font-size: 14px; }
  .modal input[type="text"] { background: #0f131c; color: #fff; border: 1px solid #374151; border-radius: 6px; padding: 7px 9px; font-size: 13px; }
  .modal .row { display: flex; gap: 8px; justify-content: flex-end; }
  .modal button { background: #2563eb; color: #fff; border: 0; border-radius: 6px; padding: 6px 12px; font-size: 12px; cursor: pointer; }
  .modal button.sec { background: #374151; }
  .radio-opt { display: flex; align-items: center; gap: 8px; font-size: 13px; cursor: pointer; padding: 4px 0; }
</style>
</head>
<body>
  <div id="topbar">
    <strong>CalBench Week Grid (08:00–18:00)</strong>
    <span id="metrics">ready</span>
  </div>
  <div id="cal-wrap">
    <div class="day-hdr">Time</div>
    <div class="day-hdr">Mon</div>
    <div class="day-hdr">Tue</div>
    <div class="day-hdr">Wed</div>
    <div class="day-hdr">Thu</div>
    <div class="day-hdr">Fri</div>
    <div class="time-col" id="time-col"></div>
    <div class="day-col" data-day="0" id="day-0"></div>
    <div class="day-col" data-day="1" id="day-1"></div>
    <div class="day-col" data-day="2" id="day-2"></div>
    <div class="day-col" data-day="3" id="day-3"></div>
    <div class="day-col" data-day="4" id="day-4"></div>
  </div>
  <div id="ghost"></div>

  <div id="create-modal" class="modal-bg" role="dialog" aria-modal="true" aria-label="New event">
    <div class="modal">
      <h3 id="create-heading">New Event</h3>
      <input id="event-title" type="text" aria-label="Event title" placeholder="Add title" />
      <div class="row">
        <button class="sec" id="create-cancel" type="button">Cancel</button>
        <button id="create-save" type="button">Save Event</button>
      </div>
    </div>
  </div>

  <div id="recur-modal" class="modal-bg" role="dialog" aria-modal="true" aria-label="Edit recurring event">
    <div class="modal">
      <h3>Edit recurring event</h3>
      <label class="radio-opt"><input type="radio" name="recur-scope" value="this" aria-label="This event" checked /> This event</label>
      <label class="radio-opt"><input type="radio" name="recur-scope" value="following" aria-label="This and following events" /> This and following events</label>
      <div class="row">
        <button class="sec" id="recur-cancel" type="button">Cancel</button>
        <button id="recur-apply" type="button">Apply</button>
      </div>
    </div>
  </div>

<script>
const DAYS = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri'];
const START_HOUR = 8; // 08:00..18:00 (10 hours = 600px, 60px/hr, 30px/30m)
const PX_PER_MIN = 1; // 60px per 60 min

function fmtTime(minsFromStart) {
  const total = START_HOUR * 60 + minsFromStart;
  const h = Math.floor(total / 60), m = total % 60;
  return `${String(h).padStart(2, '0')}:${String(m).padStart(2, '0')}`;
}
function snap30(mins) {
  return Math.max(0, Math.min(600, Math.round(mins / 30) * 30));
}

// Build time labels and 30-min interactive slots
const timeCol = document.getElementById('time-col');
for (let h = 0; h < 10; h++) {
  const d = document.createElement('div');
  d.className = 'time-lbl';
  d.textContent = fmtTime(h * 60);
  timeCol.appendChild(d);
}
const dayCols = DAYS.map((_, i) => document.getElementById(`day-${i}`));
dayCols.forEach((col, dIdx) => {
  for (let s = 0; s < 20; s++) {
    const slot = document.createElement('div');
    slot.className = 'slot';
    slot.style.top = `${s * 30}px`;
    slot.setAttribute('role', 'gridcell');
    slot.setAttribute('tabindex', '-1');
    slot.setAttribute('data-slot', `${DAYS[dIdx]} ${fmtTime(s * 30)}`);
    slot.setAttribute('aria-label', `${DAYS[dIdx]} ${fmtTime(s * 30)}`);
    col.appendChild(slot);
  }
});

let nextId = 2;
const events = [
  { id: 1, title: 'Weekly Standup', day: 0, start: 60, dur: 30, recurring: true }, // Mon 09:00-09:30
];
let trustedDrags = 0, createdCount = 0, movedCount = 0, resizedCount = 0, duplicatedCount = 0;
let recurScopeApplied = 'none';
let pendingCreate = null;
let pendingRecur = null;

function renderEvents() {
  dayCols.forEach(col => col.querySelectorAll('.event-card').forEach(n => n.remove()));
  for (const ev of events) {
    const col = dayCols[ev.day];
    const card = document.createElement('div');
    card.className = 'event-card' + (ev.recurring ? ' recurring' : '');
    card.setAttribute('role', 'button');
    card.setAttribute('tabindex', '0');
    card.setAttribute('data-event-id', String(ev.id));
    card.setAttribute('aria-label', `${ev.title} (${DAYS[ev.day]} ${fmtTime(ev.start)}–${fmtTime(ev.start + ev.dur)})`);
    card.style.top = `${ev.start * PX_PER_MIN}px`;
    card.style.height = `${Math.max(24, ev.dur * PX_PER_MIN)}px`;
    card.innerHTML = `<div><strong>${ev.title}</strong></div><div class="ev-time">${DAYS[ev.day]} ${fmtTime(ev.start)}–${fmtTime(ev.start + ev.dur)}</div><div class="resize-handle" data-resize-id="${ev.id}"></div>`;
    col.appendChild(card);
  }
  updateMetrics();
}

function updateMetrics() {
  const summary = events
    .slice()
    .sort((a, b) => a.day - b.day || a.start - b.start)
    .map(e => `${e.title}@${DAYS[e.day]}_${fmtTime(e.start)}-${fmtTime(e.start + e.dur)}`)
    .join(';');
  document.getElementById('metrics').textContent =
    `trusted=${trustedDrags} created=${createdCount} moved=${movedCount} resized=${resizedCount} dup=${duplicatedCount} recur=${recurScopeApplied} | ${summary}`;
}

function floor30(mins) {
  return Math.max(0, Math.min(570, Math.floor(mins / 30) * 30));
}
function pointToDayMin(clientX, clientY) {
  let bestDay = 0, bestDist = Infinity;
  dayCols.forEach((col, i) => {
    const r = col.getBoundingClientRect();
    const dist = clientX < r.left ? r.left - clientX : (clientX > r.right ? clientX - r.right : 0);
    if (dist < bestDist) { bestDist = dist; bestDay = i; }
  });
  const r = dayCols[bestDay].getBoundingClientRect();
  const min = floor30((clientY - r.top) / PX_PER_MIN);
  return { day: bestDay, min };
}

let dragState = null;

document.addEventListener('pointerdown', (e) => {
  if (e.button !== 0) return;
  // Require real trusted pointer/mouse drag events (reject synthetic JS dispatch!).
  if (!e.isTrusted) return;
  const resizeEl = e.target.closest && e.target.closest('.resize-handle');
  const cardEl = e.target.closest && e.target.closest('.event-card');
  const slotEl = e.target.closest && e.target.closest('.slot');
  if (resizeEl) {
    const id = Number(resizeEl.dataset.resizeId);
    const ev = events.find(x => x.id === id);
    if (!ev) return;
    dragState = { kind: 'resize', ev, startY: e.clientY, origDur: ev.dur, alt: !!e.altKey };
    e.preventDefault();
  } else if (cardEl) {
    const id = Number(cardEl.dataset.eventId);
    const ev = events.find(x => x.id === id);
    if (!ev) return;
    const rc = cardEl.getBoundingClientRect();
    // Also treat grabbing within bottom 10px of card as resize!
    if (rc.bottom - e.clientY <= 10) {
      dragState = { kind: 'resize', ev, startY: e.clientY, origDur: ev.dur, alt: !!e.altKey };
    } else {
      dragState = { kind: 'move', ev, startX: e.clientX, startY: e.clientY, origDay: ev.day, origStart: ev.start, alt: !!e.altKey };
    }
    e.preventDefault();
  } else if (slotEl) {
    const p = pointToDayMin(e.clientX, e.clientY);
    dragState = { kind: 'create', day: p.day, startMin: p.min, endMin: p.min + 30 };
    e.preventDefault();
  }
});

document.addEventListener('pointermove', (e) => {
  if (!dragState) return;
  if (e.altKey) dragState.alt = true;
  if (dragState.kind === 'resize') {
    const dy = e.clientY - dragState.startY;
    dragState.newDur = Math.max(30, snap30(dragState.origDur + dy / PX_PER_MIN));
  } else if (dragState.kind === 'move') {
    const p = pointToDayMin(e.clientX, e.clientY);
    dragState.targetDay = p.day;
    dragState.targetStart = Math.max(0, Math.min(600 - dragState.ev.dur, p.min));
  } else if (dragState.kind === 'create') {
    const p = pointToDayMin(e.clientX, e.clientY);
    dragState.endMin = Math.max(dragState.startMin + 30, p.min);
  }
});

document.addEventListener('pointerup', (e) => {
  if (!dragState) return;
  const st = dragState;
  dragState = null;
  if (!e.isTrusted) return;
  trustedDrags++;
  if (e.altKey) st.alt = true;

  if (st.kind === 'create') {
    const p = pointToDayMin(e.clientX, e.clientY);
    const sMin = Math.min(st.startMin, p.min);
    const eMin = Math.max(st.startMin, p.min);
    const dur = Math.max(30, eMin - sMin);
    pendingCreate = { day: st.day, start: sMin, dur };
    document.getElementById('create-heading').textContent = `New Event (${DAYS[st.day]} ${fmtTime(sMin)}–${fmtTime(sMin + dur)})`;
    const inp = document.getElementById('event-title');
    inp.value = '';
    document.getElementById('create-modal').classList.add('open');
    inp.focus();
  } else if (st.kind === 'resize') {
    const dy = e.clientY - st.startY;
    const nd = Math.max(30, snap30(st.origDur + dy / PX_PER_MIN));
    if (nd !== st.origDur) {
      st.ev.dur = nd;
      resizedCount++;
    }
    renderEvents();
  } else if (st.kind === 'move') {
    const p = pointToDayMin(e.clientX, e.clientY);
    const tDay = p.day;
    const tStart = Math.max(0, Math.min(600 - st.ev.dur, p.min));
    if (st.alt) {
      events.push({ id: nextId++, title: st.ev.title, day: tDay, start: tStart, dur: st.ev.dur, recurring: false });
      duplicatedCount++;
      renderEvents();
    } else if (st.ev.recurring && (tDay !== st.origDay || tStart !== st.origStart)) {
      pendingRecur = { ev: st.ev, targetDay: tDay, targetStart: tStart };
      document.getElementById('recur-modal').classList.add('open');
    } else if (tDay !== st.origDay || tStart !== st.origStart) {
      st.ev.day = tDay;
      st.ev.start = tStart;
      movedCount++;
      renderEvents();
    }
  }
});

document.getElementById('create-save').onclick = () => {
  if (!pendingCreate) return;
  const title = document.getElementById('event-title').value.trim() || 'Untitled';
  events.push({ id: nextId++, title, day: pendingCreate.day, start: pendingCreate.start, dur: pendingCreate.dur, recurring: false });
  createdCount++;
  pendingCreate = null;
  document.getElementById('create-modal').classList.remove('open');
  renderEvents();
};
document.getElementById('create-cancel').onclick = () => {
  pendingCreate = null;
  document.getElementById('create-modal').classList.remove('open');
};
document.getElementById('recur-apply').onclick = () => {
  if (!pendingRecur) return;
  const chosen = document.querySelector('input[name="recur-scope"]:checked');
  recurScopeApplied = chosen ? chosen.value : 'this';
  pendingRecur.ev.day = pendingRecur.targetDay;
  pendingRecur.ev.start = pendingRecur.targetStart;
  movedCount++;
  pendingRecur = null;
  document.getElementById('recur-modal').classList.remove('open');
  renderEvents();
};
document.getElementById('recur-cancel').onclick = () => {
  pendingRecur = null;
  document.getElementById('recur-modal').classList.remove('open');
};

renderEvents();
</script>
</body>
</html>
"""


class QuietHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = APP_HTML.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        return


class McpClient:
    def __init__(self, bin_path: str, env: dict):
        self.proc = subprocess.Popen(
            [bin_path, "mcp"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
            env=env,
        )
        self._id = 0
        self.call("initialize", {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "cal-bench", "version": "1.0"}})

    def call(self, method: str, params: dict):
        self._id += 1
        req = {"jsonrpc": "2.0", "id": self._id, "method": method, "params": params}
        assert self.proc.stdin and self.proc.stdout
        self.proc.stdin.write(json.dumps(req) + "\n")
        self.proc.stdin.flush()
        while True:
            line = self.proc.stdout.readline()
            if not line:
                err = self.proc.stderr.read() if self.proc.stderr else ""
                raise RuntimeError(f"cua exited early: {err}")
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            if msg.get("id") == self._id:
                return msg

    def tool(self, name: str, args: dict):
        t0 = time.perf_counter()
        res = self.call("tools/call", {"name": name, "arguments": args})
        dt = (time.perf_counter() - t0) * 1000.0
        result = res.get("result", {})
        txt = "".join(c.get("text", "") for c in result.get("content", []) if c.get("type") == "text")
        return txt, bool(result.get("isError")), dt

    def close(self):
        try:
            self.proc.terminate()
            self.proc.wait(timeout=3)
        except Exception:
            try:
                self.proc.kill()
            except Exception:
                pass


def run_benchmark(bin_path: str, mode: str) -> dict:
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), QuietHandler)
    port = srv.server_address[1]
    th = threading.Thread(target=srv.serve_forever, daemon=True)
    th.start()
    url = f"http://127.0.0.1:{port}/"

    env = os.environ.copy()
    tmp_home = None
    if mode == "headless":
        tmp_home = tempfile.mkdtemp(prefix="diri-cua-cal-headless-")
        env["DIRI_CUA_BRIDGE_DIR"] = os.path.join(tmp_home, "no-bridge")
        env["DIRI_CUA_SETUP_HOME"] = os.path.join(tmp_home, "no-home")
        env["DIRI_CUA_FAST_WORKER"] = "1"
        for k in ("DIRI_SOCKET", "DIRI_SESSION_ID", "DIRIJOR_SOCKET", "DIRIJOR_SESSION_ID"):
            env.pop(k, None)

    cli = McpClient(bin_path, env)
    surf = None
    total_steps = 0
    total_calls = 0
    call_log = []
    t_start = time.perf_counter()

    def do_act(label: str, actions: list):
        nonlocal total_steps, total_calls
        txt, is_err, dt = cli.tool("cua_act", {"surface": surf, "actions": actions})
        total_calls += 1
        total_steps += len(actions)
        call_log.append({"label": label, "steps": len(actions), "ms": round(dt, 1), "err": is_err})
        if is_err:
            raise AssertionError(f"Step {label} failed: {txt}")
        return txt

    try:
        txt, is_err, dt = cli.tool("cua_open", {"url": url})
        if is_err:
            raise AssertionError(f"cua_open failed: {txt}")
        m_surf = re.search(r"\[(tab:[^\]]+)\]", txt)
        if not m_surf:
            raise AssertionError(f"could not parse surface id from:\n{txt}")
        surf = m_surf.group(1)
        call_log.append({"label": "open", "steps": 1, "ms": round(dt, 1), "err": False})

        # 1. Drag-to-create on empty time slots (Tue 10:00 -> Tue 11:30 = 90m) + fill title + save!
        do_act("drag_create_event", [
            {"op": "drag", "from_name": "Tue 10:00", "to_name": "Tue 11:30"},
            {"op": "fill", "role": "textbox", "name": "Event title", "text": "Design Review"},
            {"op": "click", "role": "button", "name": "Save Event"},
        ])

        # 2. Drag-to-move (Tue 10:00 -> Thu 14:00) + bottom-edge drag-to-resize (+60 min -> 14:00–16:30) in ONE batch!
        do_act("drag_move_and_resize", [
            {"op": "drag", "from_name": "Design Review", "to_name": "Thu 14:00"},
            {"op": "drag", "from_name": "Design Review", "from_edge": "bottom", "dy": 60},
        ])

        # 3. Alt/Option-drag to duplicate Design Review onto Fri 09:00!
        do_act("alt_drag_duplicate", [
            {"op": "drag", "from_name": "Design Review", "to_name": "Fri 09:00", "mods": ["alt"]},
        ])

        # 4. Drag recurring Weekly Standup (Mon 09:00 -> Mon 10:00) -> pick "This and following events" -> Apply!
        do_act("drag_recurring_and_scope", [
            {"op": "drag", "from_name": "Weekly Standup", "to_name": "Mon 10:00"},
            {"op": "click", "role": "radio", "name": "This and following events"},
            {"op": "click", "role": "button", "name": "Apply"},
        ])

        total_ms = (time.perf_counter() - t_start) * 1000.0
        obs, _, _ = cli.tool("cua_observe", {"surface": surf, "mode": "tree"})

        checks = {
            "all_5_drags_trusted": "trusted=5" in obs,
            "event_created": "created=1" in obs,
            "events_moved_2": "moved=2" in obs,
            "edge_resized": "resized=1" in obs,
            "alt_duplicated": "dup=1" in obs,
            "recurring_scope_following": "recur=following" in obs,
            "design_review_thu_resized": "Design Review@Thu_14:00-16:30" in obs,
            "design_review_fri_dup": "Design Review@Fri_09:00-11:30" in obs,
            "standup_mon_10": "Weekly Standup@Mon_10:00-10:30" in obs,
        }
        failed = [k for k, v in checks.items() if not v]
        if failed:
            raise AssertionError(f"Failed checks: {failed}\nSnapshot:\n{obs}")

        return {
            "mode": mode,
            "surface": surf,
            "passed": True,
            "total_ms": round(total_ms, 1),
            "calls": total_calls,
            "steps": total_steps,
            "checks": checks,
            "log": call_log,
        }
    finally:
        if surf:
            try:
                cli.tool("cua_close", {"surface": surf})
            except Exception:
                pass
        cli.close()
        srv.shutdown()
        if tmp_home:
            subprocess.run(["rm", "-rf", tmp_home], check=False)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default=str(pathlib.Path(__file__).resolve().parents[2] / "build" / "diri-cua"))
    ap.add_argument("--mode", choices=["extension", "headless", "both"], default="both")
    args = ap.parse_args()

    modes = ["extension", "headless"] if args.mode == "both" else [args.mode]
    results = []
    for m in modes:
        res = run_benchmark(args.bin, m)
        results.append(res)
        print(json.dumps(res, indent=2))
    print("\nSUMMARY:")
    for r in results:
        print(f"  [{r['mode']}] PASS={r['passed']} total={r['total_ms']}ms calls={r['calls']} steps={r['steps']}")


if __name__ == "__main__":
    main()
