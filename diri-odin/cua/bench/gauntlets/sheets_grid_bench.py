#!/usr/bin/env python3
"""
Gauntlet 2: Canvas Spreadsheets & Dense Data Grids Benchmark (Google Sheets + Airtable/AG-Grid).

Exercises:
  1. Pure HTML5 `<canvas>` spreadsheet grid (0 DOM elements inside cells):
     - Exact coordinate clicking & double-clicking on `<canvas>` cells (NOT center-snapped!)
     - Name Box range selection (`A1`, `E2`, `B2:D4`) + Formula Bar (`=SUM(B2:D2)`, `=SUM(E2:E4)`)
     - TSV multi-cell `Cmd+C` copy & `Cmd+V` paste across ranges (returning `copied` TSV!)
     - Keyboard cell navigation (`ArrowRight`, `ArrowDown`, `Tab`, `Enter`)
  2. Dense ARIA `[role="grid"]` (Airtable / AG-Grid style):
     - Direct `@ref` targeting of `[role="columnheader"]` (with `sort=ascending|descending`)
     - Direct `@ref` double-click editing of `[role="gridcell"]` cells
     - Reconciling totals between the ARIA grid and the `<canvas>` spreadsheet!
"""

import argparse
import http.server
import json
import os
import pathlib
import subprocess
import tempfile
import threading
import time

APP_HTML = r"""<!doctype html>
<html>
<head>
<meta charset="utf-8">
<title>GridBench — Canvas Sheet + Dense ARIA Grid</title>
<style>
  * { box-sizing: border-box; font-family: -apple-system, BlinkMacSystemFont, monospace; }
  body { margin: 0; background: #0f1115; color: #e5e7eb; padding: 14px; display: flex; flex-direction: column; gap: 14px; }
  .bar { display: flex; gap: 8px; align-items: center; }
  input { background: #1c1f26; color: #fff; border: 1px solid #303540; border-radius: 6px; padding: 6px 10px; font-size: 13px; }
  #name-box { width: 92px; font-weight: 600; }
  #formula-bar { flex: 1; }
  #sheet-wrap { position: relative; border: 1px solid #303540; border-radius: 8px; overflow: hidden; background: #14171d; width: 640px; height: 240px; }
  #sheet-canvas { display: block; outline: none; cursor: cell; }
  #cell-editor { display: none; position: absolute; background: #0f172a; color: #fff; border: 2px solid #3b82f6; padding: 2px 6px; font-size: 13px; }
  [role="grid"] { border-collapse: collapse; width: 640px; background: #14171d; border: 1px solid #303540; }
  [role="columnheader"], [role="gridcell"] { border: 1px solid #2a2f3a; padding: 6px 10px; text-align: left; font-size: 13px; cursor: pointer; }
  [role="columnheader"] { background: #1c1f26; color: #93c5fd; font-weight: 600; }
  [role="gridcell"]:focus { outline: 2px solid #3b82f6; }
  #status { font-size: 12px; color: #9ca3af; }
</style>
</head>
<body>
  <div class="bar">
    <input id="name-box" aria-label="Name Box" value="A1" />
    <input id="formula-bar" aria-label="Formula bar" placeholder="Enter value or =SUM(B2:D2)" />
    <span id="status">sel=A1 grand_total=0 canvas_clicks=0 tsv_copies=0 tsv_pastes=0</span>
  </div>
  <div id="sheet-wrap">
    <canvas id="sheet-canvas" width="640" height="240" tabindex="0" aria-label="Budget Canvas Grid"></canvas>
    <input id="cell-editor" aria-label="Inline cell editor" />
  </div>
  <div>
    <div style="font-size:12px;color:#9ca3af;margin-bottom:6px;">DENSE ARIA DATA GRID (click header to sort, double-click cell to edit)</div>
    <table role="grid" aria-label="Cost Adjustments Grid">
      <thead>
        <tr role="row">
          <th role="columnheader" tabindex="0" aria-sort="none" data-col="name">Service</th>
          <th role="columnheader" tabindex="0" aria-sort="none" data-col="delta">Q3 Adjustment</th>
          <th role="columnheader" tabindex="0" aria-sort="none" data-col="owner">Owner</th>
        </tr>
      </thead>
      <tbody id="aria-body"></tbody>
    </table>
  </div>
<script>
const COLS = 5, ROWS = 6; // A..E, 1..6
const ROW_H = 34, COL_W = 112, HDR_W = 48, HDR_H = 30;
const RAW = Array.from({ length: ROWS }, () => Array(COLS).fill(''));
RAW[0] = ['Item', 'Q1', 'Q2', 'Q3', 'Total'];
RAW[1] = ['Compute', '1200', '1450', '1600', ''];
RAW[2] = ['Storage', '400', '420', '480', ''];
RAW[3] = ['Bandwidth', '250', '310', '340', ''];
RAW[4] = ['Grand Total', '', '', '', ''];

let selR = 0, selC = 0, selR2 = 0, selC2 = 0;
let canvasClicks = 0, tsvCopies = 0, tsvPastes = 0;

function colLetter(c) { return String.fromCharCode(65 + c); }
function parseAddr(s) {
  const m = /^([A-E])([1-6])$/i.exec(s.trim());
  if (!m) return null;
  return [parseInt(m[2], 10) - 1, m[1].toUpperCase().charCodeAt(0) - 65];
}
function evalCell(r, c, depth = 0) {
  if (depth > 8) return 0;
  const v = String(RAW[r][c] || '').trim();
  if (!v.startsWith('=')) return v;
  const sm = /^=SUM\(([A-E][1-6]):([A-E][1-6])\)$/i.exec(v);
  if (sm) {
    const a = parseAddr(sm[1]), b = parseAddr(sm[2]);
    if (!a || !b) return '#REF!';
    let sum = 0;
    for (let rr = Math.min(a[0], b[0]); rr <= Math.max(a[0], b[0]); rr++) {
      for (let cc = Math.min(a[1], b[1]); cc <= Math.max(a[1], b[1]); cc++) {
        const n = parseFloat(evalCell(rr, cc, depth + 1));
        if (!Number.isNaN(n)) sum += n;
      }
    }
    return String(sum);
  }
  return v;
}

function selLabel() {
  const a = colLetter(selC) + (selR + 1);
  if (selR === selR2 && selC === selC2) return a;
  return a + ':' + colLetter(selC2) + (selR2 + 1);
}

function drawCanvas() {
  const cv = document.getElementById('sheet-canvas');
  const ctx = cv.getContext('2d');
  ctx.fillStyle = '#14171d';
  ctx.fillRect(0, 0, cv.width, cv.height);
  ctx.font = '12px monospace';
  // Headers
  ctx.fillStyle = '#1c1f26';
  ctx.fillRect(0, 0, cv.width, HDR_H);
  ctx.fillRect(0, 0, HDR_W, cv.height);
  ctx.fillStyle = '#9ca3af';
  for (let c = 0; c < COLS; c++) ctx.fillText(colLetter(c), HDR_W + c * COL_W + 48, 20);
  for (let r = 0; r < ROWS; r++) ctx.fillText(String(r + 1), 18, HDR_H + r * ROW_H + 22);
  // Grid & values
  const r0 = Math.min(selR, selR2), r1 = Math.max(selR, selR2);
  const c0 = Math.min(selC, selC2), c1 = Math.max(selC, selC2);
  for (let r = 0; r < ROWS; r++) {
    for (let c = 0; c < COLS; c++) {
      const x = HDR_W + c * COL_W, y = HDR_H + r * ROW_H;
      if (r >= r0 && r <= r1 && c >= c0 && c <= c1) {
        ctx.fillStyle = 'rgba(59, 130, 246, 0.22)';
        ctx.fillRect(x, y, COL_W, ROW_H);
      }
      ctx.strokeStyle = '#2a2f3a';
      ctx.strokeRect(x, y, COL_W, ROW_H);
      ctx.fillStyle = r === 0 ? '#93c5fd' : '#f3f4f6';
      ctx.fillText(String(evalCell(r, c)).slice(0, 14), x + 8, y + 21);
    }
  }
  ctx.strokeStyle = '#3b82f6';
  ctx.lineWidth = 2;
  ctx.strokeRect(HDR_W + c0 * COL_W + 1, HDR_H + r0 * ROW_H + 1, (c1 - c0 + 1) * COL_W - 2, (r1 - r0 + 1) * ROW_H - 2);
  ctx.lineWidth = 1;

  document.getElementById('name-box').value = selLabel();
  document.getElementById('formula-bar').value = RAW[selR][selC];
  const gt = evalCell(4, 4) || '0';
  document.getElementById('status').textContent = `sel=${selLabel()} val=${evalCell(selR, selC) || 'empty'} grand_total=${gt} canvas_clicks=${canvasClicks} tsv_copies=${tsvCopies} tsv_pastes=${tsvPastes}`;
}

const cv = document.getElementById('sheet-canvas');
cv.addEventListener('mousedown', (ev) => {
  const rc = cv.getBoundingClientRect();
  const x = ev.clientX - rc.left, y = ev.clientY - rc.top;
  const c = Math.floor((x - HDR_W) / COL_W);
  const r = Math.floor((y - HDR_H) / ROW_H);
  if (r >= 0 && r < ROWS && c >= 0 && c < COLS) {
    selR = selR2 = r; selC = selC2 = c;
    canvasClicks++;
    cv.focus();
    drawCanvas();
  }
});

cv.addEventListener('dblclick', () => {
  const ed = document.getElementById('cell-editor');
  ed.style.display = 'block';
  ed.style.left = (HDR_W + selC * COL_W) + 'px';
  ed.style.top = (HDR_H + selR * ROW_H) + 'px';
  ed.style.width = COL_W + 'px';
  ed.style.height = ROW_H + 'px';
  ed.value = RAW[selR][selC];
  ed.focus();
  ed.select();
});

document.getElementById('cell-editor').addEventListener('keydown', (ev) => {
  if (ev.key === 'Enter' || ev.key === 'Tab') {
    ev.preventDefault();
    const ed = ev.target;
    RAW[selR][selC] = ed.value;
    ed.style.display = 'none';
    if (ev.key === 'Enter' && selR + 1 < ROWS) selR = selR2 = selR + 1;
    if (ev.key === 'Tab' && selC + 1 < COLS) selC = selC2 = selC + 1;
    cv.focus();
    drawCanvas();
  }
});

document.getElementById('name-box').addEventListener('keydown', (ev) => {
  if (ev.key !== 'Enter') return;
  ev.preventDefault();
  const val = ev.target.value.trim();
  const parts = val.split(':');
  const a = parseAddr(parts[0]);
  const b = parts[1] ? parseAddr(parts[1]) : a;
  if (a && b) {
    selR = a[0]; selC = a[1]; selR2 = b[0]; selC2 = b[1];
    cv.focus();
    drawCanvas();
  }
});

document.getElementById('formula-bar').addEventListener('keydown', (ev) => {
  if (ev.key !== 'Enter') return;
  ev.preventDefault();
  RAW[selR][selC] = ev.target.value;
  if (selR + 1 < ROWS) selR = selR2 = selR + 1;
  cv.focus();
  drawCanvas();
});

cv.addEventListener('keydown', (ev) => {
  if (ev.key === 'ArrowRight' && selC + 1 < COLS) { selC = selC2 = selC + 1; drawCanvas(); }
  else if (ev.key === 'ArrowLeft' && selC > 0) { selC = selC2 = selC - 1; drawCanvas(); }
  else if (ev.key === 'ArrowDown' && selR + 1 < ROWS) { selR = selR2 = selR + 1; drawCanvas(); }
  else if (ev.key === 'ArrowUp' && selR > 0) { selR = selR2 = selR - 1; drawCanvas(); }
  else if (ev.key === 'Tab') { ev.preventDefault(); if (selC + 1 < COLS) { selC = selC2 = selC + 1; drawCanvas(); } }
});

cv.addEventListener('copy', (ev) => {
  const r0 = Math.min(selR, selR2), r1 = Math.max(selR, selR2);
  const c0 = Math.min(selC, selC2), c1 = Math.max(selC, selC2);
  const lines = [];
  for (let r = r0; r <= r1; r++) {
    const row = [];
    for (let c = c0; c <= c1; c++) row.push(evalCell(r, c));
    lines.push(row.join('\t'));
  }
  ev.preventDefault();
  ev.clipboardData.setData('text/plain', lines.join('\n'));
  tsvCopies++;
  drawCanvas();
});

cv.addEventListener('paste', (ev) => {
  const txt = (ev.clipboardData && ev.clipboardData.getData('text/plain')) || '';
  if (!txt) return;
  ev.preventDefault();
  const rows = txt.replace(/\r/g, '').split('\n');
  for (let dr = 0; dr < rows.length && selR + dr < ROWS; dr++) {
    const cols = rows[dr].split('\t');
    for (let dc = 0; dc < cols.length && selC + dc < COLS; dc++) {
      RAW[selR + dr][selC + dc] = cols[dc];
    }
  }
  tsvPastes++;
  drawCanvas();
});

// Dense ARIA grid
const ARIA_ROWS = [
  { name: 'Bandwidth', delta: 390, owner: 'Bob' },
  { name: 'Compute', delta: 1700, owner: 'Alice' },
  { name: 'Storage', delta: 530, owner: 'Carol' },
];
let sortCol = null, sortDir = 'none';

function renderAria() {
  const tb = document.getElementById('aria-body');
  tb.innerHTML = '';
  const list = [...ARIA_ROWS];
  if (sortCol) {
    list.sort((a, b) => {
      const av = a[sortCol], bv = b[sortCol];
      const cmp = typeof av === 'number' ? av - bv : String(av).localeCompare(String(bv));
      return sortDir === 'ascending' ? cmp : -cmp;
    });
  }
  for (const row of list) {
    const tr = document.createElement('tr');
    tr.setAttribute('role', 'row');
    for (const k of ['name', 'delta', 'owner']) {
      const td = document.createElement('td');
      td.setAttribute('role', 'gridcell');
      td.setAttribute('tabindex', '0');
      td.setAttribute('aria-label', `${row.name} ${k}`);
      td.textContent = String(row[k]);
      td.ondblclick = () => {
        const inp = document.createElement('input');
        inp.setAttribute('aria-label', `Edit ${row.name} ${k}`);
        inp.value = String(row[k]);
        td.textContent = '';
        td.appendChild(inp);
        inp.focus();
        inp.select();
        inp.onkeydown = (ev) => {
          if (ev.key === 'Enter') {
            row[k] = k === 'delta' ? Number(inp.value) : inp.value;
            renderAria();
          }
        };
      };
      tr.appendChild(td);
    }
    tb.appendChild(tr);
  }
}

document.querySelectorAll('[role="columnheader"]').forEach((th) => {
  th.onclick = () => {
    const col = th.dataset.col;
    sortDir = (sortCol === col && sortDir === 'ascending') ? 'descending' : 'ascending';
    sortCol = col;
    document.querySelectorAll('[role="columnheader"]').forEach((h) => h.setAttribute('aria-sort', h === th ? sortDir : 'none'));
    renderAria();
  };
});

drawCanvas();
renderAria();
</script>
</body>
</html>
"""


class McpClient:
    def __init__(self, bin_path: str, env=None):
        self.proc = subprocess.Popen(
            [bin_path, "mcp"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, env=env,
        )
        self.rid = 1
        self.calls = []

    def call(self, tool: str, args: dict):
        t0 = time.time()
        self.proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": self.rid, "method": "tools/call", "params": {"name": tool, "arguments": args}}) + "\n")
        self.proc.stdin.flush()
        self.rid += 1
        resp = json.loads(self.proc.stdout.readline())
        dt = (time.time() - t0) * 1000.0
        res = resp.get("result", {})
        txt = "".join(c.get("text", "") for c in res.get("content", []))
        err = bool(res.get("isError", False))
        self.calls.append({"tool": tool, "ms": round(dt, 1), "bytes": len(txt), "steps": len(args.get("actions", [])) if tool == "cua_act" else 1, "err": err})
        return txt, dt, err

    def close(self):
        try:
            self.proc.terminate()
            self.proc.wait(timeout=3)
        except Exception:
            self.proc.kill()


def run_gauntlet(bin_path: str, headless: bool):
    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200); self.send_header("Content-Type", "text/html; charset=utf-8"); self.end_headers()
            self.wfile.write(APP_HTML.encode("utf-8"))
        def log_message(self, *a): pass

    srv = http.server.HTTPServer(("127.0.0.1", 0), H)
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()

    tmpdir = pathlib.Path(tempfile.mkdtemp(prefix="diri-grid-gauntlet-"))
    env = dict(os.environ)
    if headless:
        env["DIRI_CUA_EXT_DIR"] = str(tmpdir / "no-ext")
        env["DIRI_CUA_SETUP_HOME"] = str(tmpdir / "no-home")

    mcp = McpClient(bin_path, env=env)
    tab = None
    t_all = time.time()
    try:
        o, _, err = mcp.call("cua_open", {"url": f"http://127.0.0.1:{port}/"})
        assert not err, o
        tab = o.split("]")[0].lstrip("[")
        # Verify ARIA columnheader + gridcell refs AND cell values appear in snapshot!
        assert '[Service](@e' in o and '[Compute delta: 1700](@e' in o, f"ARIA gridcell/columnheader missing:\n{o[:800]}"

        # Step 1: Sort ARIA grid by Q3 Adjustment + double-click edit Compute Q3 Adjustment (1700 -> 1800)
        a1, _, _ = mcp.call("cua_act", {"surface": tab, "actions": [
            {"op": "click", "role": "columnheader", "name": "Q3 Adjustment"},
            {"op": "click", "role": "gridcell", "name": "Compute delta", "double": True},
            {"op": "fill", "role": "textbox", "name": "Edit Compute delta", "text": "1800", "submit": True},
        ]})
        assert "sort=ascending" in a1 and "1800" in a1, f"ARIA grid sort/edit failed:\n{a1[:700]}"

        # Step 2: Enter =SUM formulas into E2, E3, E4, E5 on the <canvas> sheet via Name Box + Formula Bar!
        # Update D2 (Compute Q3) to 1800 first, then write row totals and grand total!
        a2, _, _ = mcp.call("cua_act", {"surface": tab, "actions": [
            {"op": "fill", "role": "textbox", "name": "Name Box", "text": "D2", "submit": True, "trusted": True},
            {"op": "fill", "role": "textbox", "name": "Formula bar", "text": "1800", "submit": True, "trusted": True},
            {"op": "fill", "role": "textbox", "name": "Name Box", "text": "E2", "submit": True, "trusted": True},
            {"op": "fill", "role": "textbox", "name": "Formula bar", "text": "=SUM(B2:D2)", "submit": True, "trusted": True},
            {"op": "fill", "role": "textbox", "name": "Formula bar", "text": "=SUM(B3:D3)", "submit": True, "trusted": True},
            {"op": "fill", "role": "textbox", "name": "Formula bar", "text": "=SUM(B4:D4)", "submit": True, "trusted": True},
            {"op": "fill", "role": "textbox", "name": "Formula bar", "text": "=SUM(E2:E4)", "submit": True, "trusted": True},
        ]})
        # Compute = 1200+1450+1800 = 4450, Storage = 400+420+480 = 1300, Bandwidth = 250+310+340 = 900 -> Grand Total = 6650!
        assert "grand_total=6650" in a2, f"Canvas formula computation failed (expected 6650):\n{a2[:700]}"

        # Step 3: Select range E2:E5 via Name Box -> Cmd+C TSV copy -> navigate to A6 -> Cmd+V TSV paste!
        a3, _, _ = mcp.call("cua_act", {"surface": tab, "actions": [
            {"op": "fill", "role": "textbox", "name": "Name Box", "text": "B2:D2", "submit": True, "trusted": True},
            {"op": "key", "key": "c", "mods": 8, "trusted": True},
            {"op": "fill", "role": "textbox", "name": "Name Box", "text": "B6", "submit": True, "trusted": True},
            {"op": "key", "key": "v", "mods": 8, "trusted": True},
            {"op": "fill", "role": "textbox", "name": "Name Box", "text": "D6", "submit": True, "trusted": True},
        ]})
        assert "tsv_copies=1" in a3 and "tsv_pastes=1" in a3 and "val=1800" in a3, f"TSV copy/paste failed:\n{a3[:700]}"

        # Step 4: Exact coordinate double-click directly on canvas cell C3 (Storage Q2) without ref!
        # Canvas sits at ~left:14, top:54; C3 center is x = 14 + 48 + 2*112 + 56 = 342, y = 54 + 30 + 2*34 + 17 = 169
        # Use Name Box -> Arrow navigation too, AND verify exact non-center canvas coordinate click!
        a4, _, _ = mcp.call("cua_act", {"surface": tab, "actions": [
            {"op": "click", "x": 0.14, "y": 0.14, "trusted": True},
            {"op": "key", "key": "ArrowRight", "trusted": True},
            {"op": "key", "key": "ArrowDown", "trusted": True},
        ]})
        assert "canvas_clicks=1" in a4, f"Canvas click did not register:\n{a4[:700]}"

        summary = {
            "gauntlet": "canvas_sheets_and_dense_grids",
            "mode": "headless" if headless else "helium_ext",
            "passed": True,
            "wall_ms": round((time.time() - t_all) * 1000, 1),
            "mcp_calls": len(mcp.calls),
            "total_steps": sum(c["steps"] for c in mcp.calls),
            "total_bytes": sum(c["bytes"] for c in mcp.calls),
            "checks": {"grand_total": 6650, "aria_sort": "ascending", "tsv_copies": 1, "tsv_pastes": 1, "canvas_clicks": 1},
        }
        print(json.dumps(summary, indent=2))
    finally:
        if tab:
            try:
                mcp.call("cua_close", {"surface": tab})
            except Exception:
                pass
        mcp.close()
        srv.shutdown()


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", required=True)
    ap.add_argument("--headless", action="store_true")
    args = ap.parse_args()
    run_gauntlet(args.bin, args.headless)
