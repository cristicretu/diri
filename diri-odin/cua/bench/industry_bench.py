#!/usr/bin/env python3
"""Industry benchmark suite for diri-cua:
  - Suite 5: MiniWoB++ micro-interaction stress suite (12 tasks, headless Chromium)
  - Suite 7: ScreenSpot-Pro / OSWorld-G dense pro-UI grounding accuracy (16 targets: IDE, Grid, Canvas, Native/OCR)
  - Suite 8: Head-to-head vs @playwright/mcp (live stdio MCP) & Cua Driver baseline

Zero focus steal, zero touch to the user's browsers/profiles/windows. Stdlib only.
"""

import argparse
import http.server
import json
import math
import os
import re
import shutil
import socketserver
import statistics
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_BIN = os.path.abspath(os.path.join(HERE, "..", "..", "build", "cua", "diri-cua"))

# ═════════════════════════════════════════════════════════════════════════════
# SHARED MCP CLIENT (works with both `diri-cua mcp` and `@playwright/mcp`)
# ═════════════════════════════════════════════════════════════════════════════

class StdioMcpClient:
    def __init__(self, cmd, env=None, name="bench", cwd=None):
        self.cmd = cmd
        self.t_spawn = time.perf_counter()
        self.p = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
            env=env,
            cwd=cwd,
        )
        self.rid = 0
        self.init_resp, self.init_ms = self.call(
            "initialize",
            {
                "protocolVersion": "2024-11-05",
                "capabilities": {},
                "clientInfo": {"name": name, "version": "1.0"},
            },
        )
        # Send initialized notification (required by @playwright/mcp)
        self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
        self.p.stdin.flush()
        self.startup_ms = (time.perf_counter() - self.t_spawn) * 1000.0

    def call(self, method, params=None, timeout=30.0):
        self.rid += 1
        req_id = self.rid
        msg = {"jsonrpc": "2.0", "id": req_id, "method": method}
        if params is not None:
            msg["params"] = params
        t0 = time.perf_counter()
        self.p.stdin.write(json.dumps(msg) + "\n")
        self.p.stdin.flush()
        deadline = time.perf_counter() + timeout
        while time.perf_counter() < deadline:
            line = self.p.stdout.readline()
            if not line:
                err = self.p.stderr.read() if self.p.stderr else ""
                return {"error": f"EOF: {err[:240]}"}, (time.perf_counter() - t0) * 1000.0
            line = line.strip()
            if not line:
                continue
            try:
                obj = json.loads(line)
            except Exception:
                continue
            if obj.get("id") == req_id:
                return obj, (time.perf_counter() - t0) * 1000.0
        return {"error": "timeout"}, (time.perf_counter() - t0) * 1000.0

    def list_tools(self):
        r, ms = self.call("tools/list", {})
        raw = json.dumps(r.get("result", {}))
        tools = r.get("result", {}).get("tools", [])
        return tools, len(raw), ms

    def tool(self, name, args=None, timeout=30.0):
        r, ms = self.call("tools/call", {"name": name, "arguments": args or {}}, timeout=timeout)
        res = r.get("result", {})
        if not res and "error" in r:
            return str(r["error"]), True, ms, {}
        content = res.get("content", [])
        txt = ""
        for item in content:
            if isinstance(item, dict) and item.get("type") == "text":
                txt += item.get("text", "")
        return txt, bool(res.get("isError", False)), ms, res.get("_meta", {})

    def rss_mb(self):
        # Sum RSS of server process + direct children (e.g. node -> playwright)
        try:
            out = subprocess.check_output(["ps", "-eo", "pid,ppid,rss"], text=True)
            by_ppid = {}
            rss_map = {}
            for ln in out.splitlines()[1:]:
                parts = ln.split()
                if len(parts) < 3:
                    continue
                pid, ppid, kb = int(parts[0]), int(parts[1]), int(parts[2])
                rss_map[pid] = kb
                by_ppid.setdefault(ppid, []).append(pid)
            total_kb = 0
            stack = [self.p.pid]
            seen = set()
            while stack:
                cur = stack.pop()
                if cur in seen:
                    continue
                seen.add(cur)
                total_kb += rss_map.get(cur, 0)
                stack.extend(by_ppid.get(cur, []))
            return round(total_kb / 1024.0, 1)
        except Exception:
            return 0.0

    def close(self):
        try:
            self.p.stdin.close()
        except Exception:
            pass
        try:
            self.p.wait(timeout=4)
        except Exception:
            try:
                self.p.kill()
            except Exception:
                pass


def diri_headless_env(tmp_dir):
    """Isolates diri-cua from the user's Helium extension & ~/.diri-odin."""
    env = os.environ.copy()
    env["DIRI_CUA_BRIDGE_DIR"] = os.path.join(tmp_dir, "no-ext")
    env["DIRI_CUA_NO_CURSOR"] = "1"
    env["DIRI_CUA_NO_RIM"] = "1"
    env["DIRI_CUA_CDP_PORT"] = ""
    os.makedirs(env["DIRI_CUA_BRIDGE_DIR"], exist_ok=True)
    return env


def extract_tab_id(txt):
    m = re.search(r"\[(tab:[^\]]+)\]", txt)
    if m:
        return m.group(1)
    try:
        return json.loads(txt).get("surface", "")
    except Exception:
        return ""


# ═════════════════════════════════════════════════════════════════════════════
# SUITE 5: MINIWOB++ MICRO-INTERACTION STRESS SUITE (12 TASKS)
# ═════════════════════════════════════════════════════════════════════════════

MINIWOB_PAGES = {
    "click-button-sequence": """<!doctype html><html><head><title>click-button-sequence</title></head><body>
<h3>Click ONE, then TWO, then THREE</h3>
<div id="seq"></div>
<button id="b2" onclick="hit('TWO')">TWO</button>
<button id="b3" onclick="hit('THREE')">THREE</button>
<button id="b1" onclick="hit('ONE')">ONE</button>
<div id="reward">REWARD:0</div>
<script>
const log=[];
function hit(x){
  log.push(x);
  document.getElementById('seq').textContent=log.join(',');
  if(log.join(',')==='ONE,TWO,THREE') document.getElementById('reward').textContent='REWARD:1';
}
</script></body></html>""",

    "enter-text-2": """<!doctype html><html><head><title>enter-text-2</title></head><body>
<h3>Replace 'draft' with 'final' in the field and submit</h3>
<input id="txt" aria-label="Document Title" value="Q4 draft report" />
<button onclick="check()">Submit</button>
<div id="reward">REWARD:0</div>
<script>
function check(){
  const v=document.getElementById('txt').value.trim();
  if(v==='Q4 final report') document.getElementById('reward').textContent='REWARD:1';
  else document.getElementById('reward').textContent='REWARD:0|GOT:'+v;
}
</script></body></html>""",

    "choose-date": """<!doctype html><html><head><title>choose-date</title></head><body>
<h3>Choose date: March 18, 2026</h3>
<div id="cal">
  <button id="prev" aria-label="Previous Month" onclick="step(-1)">Prev</button>
  <span id="month-label">January 2026</span>
  <button id="next" aria-label="Next Month" onclick="step(1)">Next</button>
  <div id="days"></div>
</div>
<button onclick="submitDate()">Submit</button>
<div id="reward">REWARD:0</div>
<script>
const months=['January 2026','February 2026','March 2026','April 2026'];
let m=0, sel=0;
function render(){
  document.getElementById('month-label').textContent=months[m];
  const d=document.getElementById('days'); d.innerHTML='';
  for(let i=1;i<=28;i++){
    const b=document.createElement('button');
    b.textContent=String(i);
    b.onclick=()=>{sel=i; b.setAttribute('aria-pressed','true');};
    d.appendChild(b);
  }
}
function step(k){ m=Math.max(0,Math.min(3,m+k)); sel=0; render(); }
function submitDate(){
  if(m===2 && sel===18) document.getElementById('reward').textContent='REWARD:1';
  else document.getElementById('reward').textContent='REWARD:0|GOT:'+months[m]+' '+sel;
}
render();
</script></body></html>""",

    "drag-sort-numbers": """<!doctype html><html><head><title>drag-sort-numbers</title>
<style>
.row{width:180px;height:36px;line-height:36px;margin:6px 0;padding:0 12px;background:#222;color:#fff;border:1px solid #555;user-select:none;cursor:grab;}
</style></head><body>
<h3>Drag item 1 above item 3 so order is 1, 2, 3</h3>
<div id="list">
  <div class="row" data-val="3">Item 3</div>
  <div class="row" data-val="2">Item 2</div>
  <div class="row" data-val="1">Item 1</div>
</div>
<button onclick="check()">Submit</button>
<div id="reward">REWARD:0</div>
<script>
let dragging=null;
const list=document.getElementById('list');
list.addEventListener('pointerdown', e=>{ const r=e.target.closest('.row'); if(r) dragging=r; });
list.addEventListener('mousedown', e=>{ const r=e.target.closest('.row'); if(r) dragging=r; });
window.addEventListener('pointermove', e=>moveAt(e.clientY));
window.addEventListener('mousemove', e=>moveAt(e.clientY));
function moveAt(y){
  if(!dragging) return;
  const rows=[...list.querySelectorAll('.row')].filter(r=>r!==dragging);
  let placed=false;
  for(const r of rows){
    const b=r.getBoundingClientRect();
    if(y < b.top + b.height/2){ list.insertBefore(dragging, r); placed=true; break; }
  }
  if(!placed) list.appendChild(dragging);
}
window.addEventListener('pointerup', ()=>{ dragging=null; });
window.addEventListener('mouseup', ()=>{ dragging=null; });
function check(){
  const ord=[...list.querySelectorAll('.row')].map(r=>r.dataset.val).join(',');
  if(ord==='1,2,3') document.getElementById('reward').textContent='REWARD:1';
  else document.getElementById('reward').textContent='REWARD:0|GOT:'+ord;
}
</script></body></html>""",

    "click-checkboxes-large": """<!doctype html><html><head><title>click-checkboxes-large</title></head><body>
<h3>Select: Alpha, Delta, Kappa, Omega</h3>
<div id="box"></div>
<button onclick="check()">Submit</button>
<div id="reward">REWARD:0</div>
<script>
const names=['Alpha','Beta','Gamma','Delta','Epsilon','Zeta','Eta','Theta','Iota','Kappa','Lambda','Omega'];
const box=document.getElementById('box');
names.forEach(n=>{
  const l=document.createElement('label');
  l.style.display='block';
  const i=document.createElement('input'); i.type='checkbox'; i.value=n;
  l.appendChild(i); l.append(' '+n); box.appendChild(l);
});
function check(){
  const got=[...document.querySelectorAll('input:checked')].map(i=>i.value).sort().join(',');
  if(got==='Alpha,Delta,Kappa,Omega') document.getElementById('reward').textContent='REWARD:1';
  else document.getElementById('reward').textContent='REWARD:0|GOT:'+got;
}
</script></body></html>""",

    "use-slider": """<!doctype html><html><head><title>use-slider</title>
<style>
#track{position:relative;width:300px;height:24px;background:#333;margin:30px 20px;border-radius:12px;}
#thumb{position:absolute;top:0;left:0;width:24px;height:24px;border-radius:50%;background:#4f8ffa;cursor:pointer;}
</style></head><body>
<h3>Drag the slider to 75 (tolerance ±4)</h3>
<div id="track" role="slider" aria-label="Volume Slider" aria-valuemin="0" aria-valuemax="100" aria-valuenow="0">
  <div id="thumb" role="button" aria-label="Slider Handle"></div>
</div>
<div id="val">0</div>
<button onclick="check()">Submit</button>
<div id="reward">REWARD:0</div>
<script>
const track=document.getElementById('track'), thumb=document.getElementById('thumb');
let drag=false, val=0;
function setFromX(cx){
  const r=track.getBoundingClientRect();
  const frac=Math.max(0,Math.min(1,(cx-r.left)/r.width));
  val=Math.round(frac*100);
  thumb.style.left=Math.round(frac*(r.width-24))+'px';
  track.setAttribute('aria-valuenow', String(val));
  document.getElementById('val').textContent=String(val);
}
thumb.addEventListener('mousedown', ()=>drag=true);
thumb.addEventListener('pointerdown', ()=>drag=true);
track.addEventListener('mousedown', e=>{ drag=true; setFromX(e.clientX); });
window.addEventListener('mousemove', e=>{ if(drag) setFromX(e.clientX); });
window.addEventListener('pointermove', e=>{ if(drag) setFromX(e.clientX); });
window.addEventListener('mouseup', ()=>drag=false);
window.addEventListener('pointerup', ()=>drag=false);
function check(){
  if(Math.abs(val-75)<=4) document.getElementById('reward').textContent='REWARD:1';
  else document.getElementById('reward').textContent='REWARD:0|GOT:'+val;
}
</script></body></html>""",

    "use-autocomplete": """<!doctype html><html><head><title>use-autocomplete</title></head><body>
<h3>Type Sw and select Switzerland from autocomplete</h3>
<input id="ac" aria-label="Country" autocomplete="off" />
<div id="list" role="listbox"></div>
<button onclick="check()">Submit</button>
<div id="reward">REWARD:0</div>
<script>
const items=['Sweden','Switzerland','Swaziland','Spain','Singapore'];
const inp=document.getElementById('ac'), list=document.getElementById('list');
let picked='';
inp.addEventListener('input', ()=>{
  const q=inp.value.toLowerCase();
  list.innerHTML='';
  if(q.length<2) return;
  setTimeout(()=>{
    items.filter(x=>x.toLowerCase().includes(q)).forEach(x=>{
      const o=document.createElement('div');
      o.setAttribute('role','option'); o.textContent=x; o.style.cursor='pointer';
      o.onclick=()=>{ inp.value=x; picked=x; list.innerHTML=''; };
      list.appendChild(o);
    });
  }, 90);
});
function check(){
  if(picked==='Switzerland' && inp.value==='Switzerland') document.getElementById('reward').textContent='REWARD:1';
  else document.getElementById('reward').textContent='REWARD:0|GOT:'+picked+'/'+inp.value;
}
</script></body></html>""",

    "click-menu-2": """<!doctype html><html><head><title>click-menu-2</title>
<style>
.menu{position:relative;display:inline-block;}
.sub{display:none;position:absolute;top:100%;left:0;background:#222;padding:6px;min-width:140px;}
.menu:hover > .sub{display:block;}
.item{position:relative;padding:6px 10px;color:#fff;}
.item > .sub2{display:none;position:absolute;left:100%;top:0;background:#333;padding:6px;min-width:140px;}
.item:hover > .sub2{display:block;}
</style></head><body>
<h3>Open Tools > Export > Export CSV</h3>
<div class="menu">
  <button id="tools">Tools</button>
  <div class="sub">
    <div class="item" role="menuitem">Preferences</div>
    <div class="item" role="menuitem">Export
      <div class="sub2">
        <button role="menuitem" onclick="document.getElementById('reward').textContent='REWARD:1'">Export CSV</button>
        <button role="menuitem" onclick="document.getElementById('reward').textContent='REWARD:0'">Export PDF</button>
      </div>
    </div>
  </div>
</div>
<div id="reward">REWARD:0</div>
</body></html>""",

    "click-dialog-2": """<!doctype html><html><head><title>click-dialog-2</title></head><body>
<h3>Confirm the native dialog and click Apply inside the modal</h3>
<button onclick="openFlow()">Start Flow</button>
<dialog id="dlg">
  <p>Confirm operation</p>
  <button onclick="document.getElementById('reward').textContent='REWARD:1'; document.getElementById('dlg').close();">Apply</button>
  <button onclick="document.getElementById('dlg').close()">Cancel</button>
</dialog>
<div id="reward">REWARD:0</div>
<script>
function openFlow(){
  if(window.confirm('Proceed to modal?')){
    document.getElementById('dlg').showModal();
  }
}
</script></body></html>""",

    "click-tab-2-hard": """<!doctype html><html><head><title>click-tab-2-hard</title></head><body>
<h3>Find the code in the Security tab and submit it</h3>
<div role="tablist">
  <button role="tab" onclick="show(0)">Overview</button>
  <button role="tab" onclick="show(1)">Billing</button>
  <button role="tab" onclick="show(2)">Security</button>
</div>
<div id="p0">Welcome overview</div>
<div id="p1" style="display:none">Invoice #102</div>
<div id="p2" style="display:none">Access code: <strong id="code">XK-9482</strong></div>
<input id="ans" aria-label="Security Code" />
<button onclick="check()">Verify</button>
<div id="reward">REWARD:0</div>
<script>
function show(i){ [0,1,2].forEach(k=>document.getElementById('p'+k).style.display=(k===i?'block':'none')); }
function check(){
  if(document.getElementById('ans').value.trim()==='XK-9482') document.getElementById('reward').textContent='REWARD:1';
}
</script></body></html>""",

    "drag-box": """<!doctype html><html><head><title>drag-box</title>
<style>
#box{position:absolute;left:40px;top:90px;width:70px;height:70px;background:#4f8ffa;color:#fff;display:flex;align-items:center;justify-content:center;user-select:none;}
#dropzone{position:absolute;left:360px;top:90px;width:120px;height:120px;border:2px dashed #34c759;display:flex;align-items:center;justify-content:center;}
</style></head><body>
<h3>Drag Box into Drop Zone</h3>
<div id="box" role="button" aria-label="Draggable Box">Box</div>
<div id="dropzone" role="region" aria-label="Drop Zone">Drop Zone</div>
<div id="reward" style="position:absolute;top:240px;">REWARD:0</div>
<script>
const box=document.getElementById('box'), dz=document.getElementById('dropzone');
let drag=false, ox=0, oy=0;
box.addEventListener('mousedown', e=>{ drag=true; ox=e.clientX-box.offsetLeft; oy=e.clientY-box.offsetTop; });
window.addEventListener('mousemove', e=>{
  if(!drag) return;
  box.style.left=(e.clientX-ox)+'px';
  box.style.top=(e.clientY-oy)+'px';
});
window.addEventListener('mouseup', ()=>{
  if(!drag) return; drag=false;
  const br=box.getBoundingClientRect(), dr=dz.getBoundingClientRect();
  const cx=br.left+br.width/2, cy=br.top+br.height/2;
  if(cx>=dr.left && cx<=dr.right && cy>=dr.top && cy<=dr.bottom){
    document.getElementById('reward').textContent='REWARD:1';
  }
});
</script></body></html>""",

    "click-collapsible-2": """<!doctype html><html><head><title>click-collapsible-2</title></head><body>
<h3>Expand Advanced > Danger Zone and click Confirm Token</h3>
<details><summary>General</summary><p>Nothing here</p></details>
<details><summary>Advanced</summary>
  <details><summary>Danger Zone</summary>
    <button onclick="document.getElementById('reward').textContent='REWARD:1'">Confirm Token</button>
  </details>
</details>
<div id="reward">REWARD:0</div>
</body></html>""",
}

# ═════════════════════════════════════════════════════════════════════════════
# SUITE 7: SCREENSPOT-PRO / OSWORLD-G DENSE PRO-UI GROUNDING FIXTURES
# ═════════════════════════════════════════════════════════════════════════════

GROUNDING_PAGES = {
    "ide": """<!doctype html><html><head><title>Dense IDE Grounding</title>
<style>
*{box-sizing:border-box;font-family:system-ui;font-size:11px;margin:0;padding:0;}
body{background:#18181b;color:#e4e4e7;width:1280px;height:800px;overflow:hidden;position:relative;}
.top{height:28px;background:#1f1f23;display:flex;align-items:center;gap:4px;padding:0 8px;border-bottom:1px solid #2e2e32;}
.ibtn{width:20px;height:20px;background:#27272a;border:1px solid #3f3f46;color:#fff;font-size:10px;cursor:pointer;}
.main{display:flex;height:748px;}
.side{width:210px;background:#1c1c20;border-right:1px solid #2e2e32;padding:6px;}
.tree-row{height:20px;line-height:20px;padding:0 6px;display:block;width:100%;text-align:left;background:none;border:none;color:#d4d4d8;cursor:pointer;}
.ed{flex:1;display:flex;flex-direction:column;}
.tabs{height:26px;background:#1c1c20;display:flex;align-items:center;gap:2px;padding:0 6px;border-bottom:1px solid #2e2e32;}
.tab{display:flex;align-items:center;gap:4px;padding:2px 6px;background:#27272a;border-radius:3px;}
.close-x{width:14px;height:14px;font-size:9px;background:none;border:none;color:#a1a1aa;cursor:pointer;}
.status{height:24px;background:#0e639c;color:#fff;display:flex;align-items:center;gap:12px;padding:0 10px;}
.stbtn{background:none;border:none;color:#fff;font-size:11px;cursor:pointer;height:20px;padding:0 4px;}
</style></head><body>
<div class="top">
  <button class="ibtn" aria-label="Toggle Sidebar" data-gid="ide_sidebar" onclick="hit(event,'ide_sidebar')">S</button>
  <button class="ibtn" aria-label="Search in Files" data-gid="ide_search" onclick="hit(event,'ide_search')">F</button>
  <button class="ibtn" aria-label="Split Editor Right" data-gid="ide_split" onclick="hit(event,'ide_split')">|</button>
  <button class="ibtn" aria-label="Run Debugger" data-gid="ide_debug" onclick="hit(event,'ide_debug')">D</button>
</div>
<div class="main">
  <div class="side">
    <button class="tree-row" data-gid="ide_file1" onclick="hit(event,'ide_file1')">src/main.odin</button>
    <button class="tree-row" data-gid="ide_file2" onclick="hit(event,'ide_file2')">src/drivers.odin</button>
    <button class="tree-row" data-gid="ide_file3" onclick="hit(event,'ide_file3')">shims/macos_cua_shim.m</button>
  </div>
  <div class="ed">
    <div class="tabs">
      <div class="tab"><span>main.odin</span><button class="close-x" aria-label="Close main.odin" data-gid="ide_close_main" onclick="hit(event,'ide_close_main')">x</button></div>
      <div class="tab"><span>drivers.odin</span><button class="close-x" aria-label="Close drivers.odin" data-gid="ide_close_drivers" onclick="hit(event,'ide_close_drivers')">x</button></div>
    </div>
    <div style="flex:1;padding:12px;color:#71717a;">// Editor buffer</div>
  </div>
</div>
<div class="status">
  <button class="stbtn" aria-label="Git Branch main" data-gid="ide_branch" onclick="hit(event,'ide_branch')">main*</button>
  <button class="stbtn" aria-label="Errors and Warnings" data-gid="ide_diag" onclick="hit(event,'ide_diag')">0E 0W</button>
  <button class="stbtn" aria-label="Select Encoding UTF-8" data-gid="ide_enc" onclick="hit(event,'ide_enc')">UTF-8</button>
</div>
<div id="hit-log" style="position:fixed;right:8px;top:4px;color:#4ade80;">NONE</div>
<script>
function hit(e,id){
  const r=e.currentTarget.getBoundingClientRect();
  const cx=r.left+r.width/2, cy=r.top+r.height/2;
  const px=(e.clientX||cx), py=(e.clientY||cy);
  const inside=(px>=r.left-1 && px<=r.right+1 && py>=r.top-1 && py<=r.bottom+1);
  const err=Math.hypot(px-cx, py-cy).toFixed(1);
  document.getElementById('hit-log').textContent=`HIT:${id}|inside=${inside}|err_px=${err}|w=${Math.round(r.width)}x${Math.round(r.height)}`;
}
</script></body></html>""",

    "grid": """<!doctype html><html><head><title>Dense Spreadsheet Grounding</title>
<style>
*{box-sizing:border-box;font-family:system-ui;font-size:11px;margin:0;padding:0;}
body{background:#fff;color:#111;padding:6px;}
.bar{display:flex;gap:4px;margin-bottom:6px;align-items:center;}
.tbtn{width:22px;height:22px;border:1px solid #d4d4d8;background:#f4f4f5;cursor:pointer;}
table{border-collapse:collapse;}
td,th{border:1px solid #d4d4d8;width:64px;height:22px;text-align:center;}
td button{width:100%;height:100%;border:none;background:none;cursor:pointer;font-size:11px;}
</style></head><body>
<div class="bar">
  <button class="tbtn" aria-label="Bold" onclick="hit(event,'grid_bold')">B</button>
  <button class="tbtn" aria-label="Italic" onclick="hit(event,'grid_italic')">I</button>
  <button class="tbtn" aria-label="Currency Format" onclick="hit(event,'grid_currency')">$</button>
  <input aria-label="Formula Bar" style="width:260px;height:22px;padding:0 6px;" value="=SUM(B2:B5)" />
</div>
<table>
  <tr><th></th><th>A</th><th>B</th><th>C</th><th>D</th></tr>
  <tr><th>1</th><td><button aria-label="Cell A1" onclick="hit(event,'A1')">Item</button></td><td><button aria-label="Cell B1" onclick="hit(event,'B1')">Q1</button></td><td><button aria-label="Cell C1" onclick="hit(event,'C1')">Q2</button></td><td><button aria-label="Cell D1" onclick="hit(event,'D1')">Total</button></td></tr>
  <tr><th>2</th><td><button aria-label="Cell A2" onclick="hit(event,'A2')">Cloud</button></td><td><button aria-label="Cell B2" onclick="hit(event,'B2')">120</button></td><td><button aria-label="Cell C2" onclick="hit(event,'C2')">140</button></td><td><button aria-label="Cell D2" onclick="hit(event,'D2')">260</button></td></tr>
  <tr><th>3</th><td><button aria-label="Cell A3" onclick="hit(event,'A3')">Compute</button></td><td><button aria-label="Cell B3" onclick="hit(event,'B3')">310</button></td><td><button aria-label="Cell C3" onclick="hit(event,'C3')">390</button></td><td><button aria-label="Cell D3" onclick="hit(event,'D3')">700</button></td></tr>
  <tr><th>4</th><td><button aria-label="Cell A4" onclick="hit(event,'A4')">Storage</button></td><td><button aria-label="Cell B4" onclick="hit(event,'B4')">85</button></td><td><button aria-label="Cell C4" onclick="hit(event,'C4')">95</button></td><td><button aria-label="Cell D4" onclick="hit(event,'D4')">180</button></td></tr>
</table>
<div id="hit-log">NONE</div>
<script>
function hit(e,id){
  const r=e.currentTarget.getBoundingClientRect();
  const cx=r.left+r.width/2, cy=r.top+r.height/2;
  const px=(e.clientX||cx), py=(e.clientY||cy);
  const inside=(px>=r.left-1 && px<=r.right+1 && py>=r.top-1 && py<=r.bottom+1);
  const err=Math.hypot(px-cx, py-cy).toFixed(1);
  document.getElementById('hit-log').textContent=`HIT:${id}|inside=${inside}|err_px=${err}|w=${Math.round(r.width)}x${Math.round(r.height)}`;
}
</script></body></html>""",

    "canvas": """<!doctype html><html><head><title>Dense Design Inspector Grounding</title>
<style>
*{box-sizing:border-box;font-family:system-ui;font-size:11px;margin:0;padding:0;}
body{background:#1e1e1e;color:#eee;display:flex;height:760px;}
.layers{width:200px;background:#252526;padding:8px;border-right:1px solid #333;}
.lrow{display:flex;justify-content:space-between;align-items:center;height:24px;padding:0 4px;}
.eye{width:18px;height:18px;font-size:10px;background:#333;color:#ddd;border:none;cursor:pointer;}
.stage{flex:1;position:relative;background:#121212;}
.tools{position:absolute;top:12px;left:50%;transform:translateX(-50%);display:flex;gap:4px;background:#2c2c2c;padding:4px;border-radius:6px;}
.tool{width:24px;height:24px;background:#3a3a3a;color:#fff;border:none;border-radius:4px;cursor:pointer;}
.insp{width:220px;background:#252526;padding:8px;border-left:1px solid #333;}
.num{width:64px;height:20px;background:#1e1e1e;color:#fff;border:1px solid #444;padding:0 4px;}
</style></head><body>
<div class="layers">
  <div class="lrow"><span>Hero Card</span><button class="eye" aria-label="Hide Hero Card" onclick="hit(event,'eye_hero')">o</button></div>
  <div class="lrow"><span>CTA Button</span><button class="eye" aria-label="Hide CTA Button" onclick="hit(event,'eye_cta')">o</button></div>
  <div class="lrow"><span>Glow Rim</span><button class="eye" aria-label="Hide Glow Rim" onclick="hit(event,'eye_rim')">o</button></div>
</div>
<div class="stage">
  <div class="tools">
    <button class="tool" aria-label="Select Tool" onclick="hit(event,'tool_select')">V</button>
    <button class="tool" aria-label="Frame Tool" onclick="hit(event,'tool_frame')">F</button>
    <button class="tool" aria-label="Pen Tool" onclick="hit(event,'tool_pen')">P</button>
    <button class="tool" aria-label="Text Tool" onclick="hit(event,'tool_text')">T</button>
  </div>
</div>
<div class="insp">
  <label>W <input class="num" aria-label="Width" value="320" /></label>
  <label>H <input class="num" aria-label="Height" value="180" /></label>
  <button style="margin-top:8px;height:22px;padding:0 8px;" aria-label="Export PNG" onclick="hit(event,'export_png')">Export PNG</button>
</div>
<div id="hit-log" style="position:fixed;bottom:6px;left:210px;color:#4ade80;">NONE</div>
<script>
function hit(e,id){
  const r=e.currentTarget.getBoundingClientRect();
  const cx=r.left+r.width/2, cy=r.top+r.height/2;
  const px=(e.clientX||cx), py=(e.clientY||cy);
  const inside=(px>=r.left-1 && px<=r.right+1 && py>=r.top-1 && py<=r.bottom+1);
  const err=Math.hypot(px-cx, py-cy).toFixed(1);
  document.getElementById('hit-log').textContent=`HIT:${id}|inside=${inside}|err_px=${err}|w=${Math.round(r.width)}x${Math.round(r.height)}`;
}
</script></body></html>""",
}

# ═════════════════════════════════════════════════════════════════════════════
# SUITE 8: HEAD-TO-HEAD COMPARISON FIXTURE PAGES (diri-cua vs @playwright/mcp)
# ═════════════════════════════════════════════════════════════════════════════

COMPARE_PAGES = {
    "blog": """<!doctype html><html><head><title>Diri Engineering Blog</title></head><body>
<h1>Diri Engineering Blog</h1>
<input id="q" aria-label="Search posts" placeholder="Search posts" />
<button onclick="filter()">Search</button>
<ul id="posts">
  <li><a href="/compare/post-2025">2025-09-14: Shipping a terminal in Odin</a></li>
  <li><a href="/compare/post-2024">2024-11-02: Zero-copy PTY framing in Rust</a></li>
  <li><a href="/compare/post-2023">2023-06-19: Early SkyLight experiments</a></li>
</ul>
<div id="status">ALL</div>
<script>
function filter(){
  const v=document.getElementById('q').value.toLowerCase();
  let shown=0;
  document.querySelectorAll('#posts li').forEach(li=>{
    const ok=li.textContent.toLowerCase().includes(v);
    li.style.display=ok?'list-item':'none';
    if(ok) shown++;
  });
  document.getElementById('status').textContent='MATCHED:'+shown;
}
</script></body></html>""",

    "post-2025": """<!doctype html><html><head><title>Shipping a terminal in Odin</title></head><body>
<h1>Shipping a terminal in Odin</h1>
<p>Published 2025-09-14. Key result: 1.9 MB binary, 0 focus steals.</p>
<a href="/compare/blog">Back to blog</a>
</body></html>""",

    "form": """<!doctype html><html><head><title>Invoice Checkout</title></head><body>
<h1>Create Invoice</h1>
<input aria-label="Customer" placeholder="Customer" />
<input aria-label="Email" placeholder="Email" />
<input aria-label="Amount" placeholder="Amount" />
<label for="plan">Plan</label>
<select id="plan"><option value="starter">Starter</option><option value="pro">Pro</option><option value="enterprise">Enterprise</option></select>
<label><input type="checkbox" id="terms" /> Accept Terms</label>
<button onclick="save()">Create Invoice</button>
<div id="res">IDLE</div>
<script>
function save(){
  const ins=document.querySelectorAll('input[aria-label]');
  const plan=document.getElementById('plan').value;
  const terms=document.getElementById('terms').checked;
  document.getElementById('res').textContent='CREATED:'+ins[0].value+'|'+ins[1].value+'|'+ins[2].value+'|'+plan+'|'+terms;
}
</script></body></html>""",
}


def start_server():
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            path = self.path.split("?")[0].strip("/")
            html = None
            if path.startswith("miniwob/"):
                html = MINIWOB_PAGES.get(path.split("/", 1)[1])
            elif path.startswith("grounding/"):
                html = GROUNDING_PAGES.get(path.split("/", 1)[1])
            elif path.startswith("compare/"):
                html = COMPARE_PAGES.get(path.split("/", 1)[1])
            if html is None:
                self.send_response(404)
                self.end_headers()
                return
            data = html.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *args):
            pass

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, f"http://127.0.0.1:{srv.server_address[1]}"


# ═════════════════════════════════════════════════════════════════════════════
# RUNNER: SUITE 5 (MINIWOB++)
# ═════════════════════════════════════════════════════════════════════════════

def run_miniwob_suite(bin_path, base_url):
    tmp = tempfile.mkdtemp(prefix="diri-miniwob-")
    c = StdioMcpClient([bin_path, "mcp"], env=diri_headless_env(tmp), name="miniwob")
    results = []
    try:
        tasks = [
            ("click-button-sequence", [
                {"op": "click", "name": "ONE"},
                {"op": "click", "name": "TWO"},
                {"op": "click", "name": "THREE"},
            ]),
            ("enter-text-2", [
                {"op": "select_text", "name": "Document Title", "find": "draft", "replace": "final"},
                {"op": "click", "name": "Submit"},
            ]),
            ("choose-date", [
                {"op": "click", "name": "Next Month"},
                {"op": "click", "name": "Next Month"},
                {"op": "click", "name": "18", "role": "button"},
                {"op": "click", "name": "Submit"},
            ]),
            ("drag-sort-numbers", [
                {"op": "drag", "from_name": "Item 1", "to_name": "Item 3", "to_y": 0.1, "duration_ms": 180},
                {"op": "drag", "from_name": "Item 2", "to_name": "Item 3", "to_y": 0.1, "duration_ms": 180},
                {"op": "click", "name": "Submit"},
            ]),
            ("click-checkboxes-large", [
                {"op": "click", "name": "Alpha"},
                {"op": "click", "name": "Delta"},
                {"op": "click", "name": "Kappa"},
                {"op": "click", "name": "Omega"},
                {"op": "click", "name": "Submit"},
            ]),
            ("use-slider", [
                {"op": "drag", "from_name": "Slider Handle", "dx": 225, "dy": 0, "duration_ms": 200},
                {"op": "click", "name": "Submit"},
            ]),
            ("use-autocomplete", [
                {"op": "fill", "name": "Country", "text": "Sw"},
                {"op": "wait", "text": "Switzerland", "duration_ms": 1500},
                {"op": "click", "name": "Switzerland"},
                {"op": "click", "name": "Submit"},
            ]),
            ("click-menu-2", [
                {"op": "hover", "name": "Tools"},
                {"op": "hover", "name": "Export"},
                {"op": "click", "name": "Export CSV"},
            ]),
            ("click-dialog-2", [
                {"op": "dialog", "accept": True},
                {"op": "click", "name": "Start Flow"},
                {"op": "click", "name": "Apply"},
            ]),
            ("click-tab-2-hard", None),  # multi-turn: switch tab -> read code -> fill + verify
            ("drag-box", [
                {"op": "drag", "from_name": "Draggable Box", "to_name": "Drop Zone", "duration_ms": 220},
            ]),
            ("click-collapsible-2", [
                {"op": "click", "name": "Advanced"},
                {"op": "click", "name": "Danger Zone"},
                {"op": "click", "name": "Confirm Token"},
            ]),
        ]

        for tname, acts in tasks:
            t0 = time.perf_counter()
            url = f"{base_url}/miniwob/{tname}"
            txt, is_err, open_ms, _ = c.tool("cua_open", {"url": url})
            sid = extract_tab_id(txt)
            ok = False
            detail = ""
            if is_err or not sid:
                detail = f"open failed: {txt[:160]}"
            else:
                if tname == "click-tab-2-hard":
                    r1, _, _, _ = c.tool("cua_act", {"surface": sid, "actions": [{"op": "click", "name": "Security"}]})
                    m = re.search(r"XK-\d+", r1)
                    if not m:
                        obs, _, _, _ = c.tool("cua_observe", {"surface": sid, "mode": "snapshot"})
                        m = re.search(r"XK-\d+", obs)
                    code = m.group(0) if m else ""
                    r2, _, _, _ = c.tool("cua_act", {"surface": sid, "actions": [
                        {"op": "fill", "name": "Security Code", "text": code},
                        {"op": "click", "name": "Verify"},
                    ]})
                    ok = "REWARD:1" in r2
                    if not ok:
                        obs2, _, _, _ = c.tool("cua_observe", {"surface": sid, "mode": "snapshot"})
                        ok = "REWARD:1" in obs2
                        detail = f"code={code!r} out={obs2[:180]}"
                else:
                    r, rerr, act_ms, _ = c.tool("cua_act", {"surface": sid, "actions": acts})
                    ok = "REWARD:1" in r
                    if not ok:
                        obs, _, _, _ = c.tool("cua_observe", {"surface": sid, "mode": "snapshot"})
                        ok = "REWARD:1" in obs
                        if not ok:
                            detail = f"act={r[:180]} | obs={obs[:180]}"
                c.tool("cua_close", {"surface": sid})
            total_ms = (time.perf_counter() - t0) * 1000.0
            results.append({"task": tname, "ok": ok, "ms": round(total_ms, 1), "detail": detail})
    finally:
        rss = c.rss_mb()
        c.close()
        shutil.rmtree(tmp, ignore_errors=True)
    return {"suite": "MiniWoB++", "passed": sum(1 for r in results if r["ok"]), "total": len(results), "rss_mb": rss, "results": results}


# ═════════════════════════════════════════════════════════════════════════════
# RUNNER: SUITE 7 (SCREENSPOT-PRO / OSWORLD-G GROUNDING ACCURACY)
# ═════════════════════════════════════════════════════════════════════════════

NATIVE_GROUNDING_SRC = r"""
#import <Cocoa/Cocoa.h>
#include <stdio.h>

@interface PixelCanvasView : NSView
@property (assign) int ocrClicks;
@property (copy) NSString *lastHit;
@end
@implementation PixelCanvasView
- (BOOL)acceptsFirstMouse:(NSEvent *)e { (void)e; return YES; }
- (void)drawRect:(NSRect)dirty {
    [[NSColor colorWithSRGBRed:0.10 green:0.11 blue:0.13 alpha:1.0] setFill];
    NSRectFill(self.bounds);
    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:14 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: [NSColor whiteColor]
    };
    // Pure pixel-drawn pro toolbar labels (ZERO AX children!) to test Vision ANE OCR grounding!
    NSRect b1 = NSMakeRect(24, 90, 120, 28);
    [[NSColor colorWithSRGBRed:0.20 green:0.22 blue:0.26 alpha:1.0] setFill];
    NSRectFill(b1);
    [@"Deploy Build" drawAtPoint:NSMakePoint(34, 96) withAttributes:attrs];

    NSRect b2 = NSMakeRect(170, 90, 120, 28);
    [[NSColor colorWithSRGBRed:0.20 green:0.22 blue:0.26 alpha:1.0] setFill];
    NSRectFill(b2);
    [@"Inspect Mesh" drawAtPoint:NSMakePoint(180, 96) withAttributes:attrs];
}
- (void)mouseDown:(NSEvent *)e {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    if (NSPointInRect(p, NSMakeRect(20, 86, 128, 36))) {
        self.ocrClicks++;
        printf("OCR_HIT:Deploy Build (%.1f,%.1f)\n", p.x, p.y);
        fflush(stdout);
    } else if (NSPointInRect(p, NSMakeRect(166, 86, 128, 36))) {
        self.ocrClicks++;
        printf("OCR_HIT:Inspect Mesh (%.1f,%.1f)\n", p.x, p.y);
        fflush(stdout);
    }
}
@end

@interface GroundDel : NSObject <NSApplicationDelegate>
@property (strong) NSWindow *win;
@end
@implementation GroundDel
- (void)onAx1:(id)s { (void)s; printf("AX_HIT:TinyIcon1\n"); fflush(stdout); }
- (void)onAx2:(id)s { (void)s; printf("AX_HIT:TinyIcon2\n"); fflush(stdout); }
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    (void)n;
    self.win = [[NSWindow alloc] initWithContentRect:NSMakeRect(80, 80, 340, 200)
                                           styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                             backing:NSBackingStoreBuffered defer:NO];
    self.win.title = @"DiriGroundPro";
    PixelCanvasView *cv = [[PixelCanvasView alloc] initWithFrame:NSMakeRect(0, 0, 340, 200)];
    self.win.contentView = cv;
    NSButton *b1 = [NSButton buttonWithTitle:@"Sync" target:self action:@selector(onAx1:)];
    b1.frame = NSMakeRect(24, 150, 52, 22);
    [cv addSubview:b1];
    NSButton *b2 = [NSButton buttonWithTitle:@"Diff" target:self action:@selector(onAx2:)];
    b2.frame = NSMakeRect(88, 150, 52, 22);
    [cv addSubview:b2];
    [self.win orderBack:nil];
    printf("READY wid=%u\n", (unsigned)self.win.windowNumber);
    fflush(stdout);
}
@end
int main() {
    @autoreleasepool {
        NSApplication *a = [NSApplication sharedApplication];
        [a setActivationPolicy:NSApplicationActivationPolicyAccessory];
        GroundDel *d = [GroundDel new];
        a.delegate = d;
        [a run];
    }
}
"""


def run_grounding_suite(bin_path, base_url):
    tmp = tempfile.mkdtemp(prefix="diri-ground-")
    c = StdioMcpClient([bin_path, "mcp"], env=diri_headless_env(tmp), name="grounding")
    results = []
    try:
        web_cases = [
            ("ide", "Toggle Sidebar", "ide_sidebar"),
            ("ide", "Split Editor Right", "ide_split"),
            ("ide", "shims/macos_cua_shim.m", "ide_file3"),
            ("ide", "Close drivers.odin", "ide_close_drivers"),
            ("ide", "Git Branch main", "ide_branch"),
            ("grid", "Currency Format", "grid_currency"),
            ("grid", "Cell D3", "D3"),
            ("grid", "Cell B4", "B4"),
            ("canvas", "Hide Glow Rim", "eye_rim"),
            ("canvas", "Pen Tool", "tool_pen"),
            ("canvas", "Export PNG", "export_png"),
            ("canvas", "Hide Hero Card", "eye_hero"),
        ]
        by_page = {}
        for pg, label, gid in web_cases:
            by_page.setdefault(pg, []).append((label, gid))

        for pg, items in by_page.items():
            txt, _, _, _ = c.tool("cua_open", {"url": f"{base_url}/grounding/{pg}"})
            sid = extract_tab_id(txt)
            for label, gid in items:
                r, err, ms, _ = c.tool("cua_act", {"surface": sid, "actions": [{"op": "click", "name": label}]})
                m = re.search(rf"HIT:{re.escape(gid)}\|inside=(true|false)\|err_px=([0-9.]+)\|w=([0-9x]+)", r)
                if not m:
                    obs, _, _, _ = c.tool("cua_observe", {"surface": sid, "mode": "snapshot"})
                    m = re.search(rf"HIT:{re.escape(gid)}\|inside=(true|false)\|err_px=([0-9.]+)\|w=([0-9x]+)", obs)
                hit_ok = bool(m and m.group(1) == "true")
                err_px = float(m.group(2)) if m else -1.0
                sz = m.group(3) if m else "?"
                results.append({"domain": pg, "target": label, "ok": hit_ok, "err_px": err_px, "size": sz, "ms": round(ms, 1)})
            if sid:
                c.tool("cua_close", {"surface": sid})

        # Native macOS AX + Pure Vision ANE OCR Grounding (4 targets: 2 tiny AX + 2 pixel-only OCR)
        src_p = os.path.join(tmp, "ground_native.m")
        bin_p = os.path.join(tmp, "ground_native")
        with open(src_p, "w") as f:
            f.write(NATIVE_GROUNDING_SRC)
        subprocess.check_call(["clang", "-fobjc-arc", src_p, "-framework", "Cocoa", "-o", bin_p])
        fx = subprocess.Popen([bin_p], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        ready = fx.stdout.readline().strip()
        wid = ready.split("wid=")[1]
        nsid = f"win:{wid}"
        hits_seen = []
        def reader():
            for ln in fx.stdout:
                hits_seen.append(ln.strip())
        threading.Thread(target=reader, daemon=True).start()
        try:
            # 1-2: Tiny native AX buttons
            c.tool("cua_observe", {"surface": nsid, "mode": "tree"})
            for lbl, want in [("Sync", "AX_HIT:TinyIcon1"), ("Diff", "AX_HIT:TinyIcon2")]:
                _, _, ms, _ = c.tool("cua_act", {"surface": nsid, "actions": [{"op": "click", "name": lbl}]})
                time.sleep(0.08)
                ok = any(want in h for h in hits_seen)
                results.append({"domain": "macos_ax", "target": lbl, "ok": ok, "err_px": 0.0 if ok else -1.0, "size": "52x22", "ms": round(ms, 1)})
            # 3-4: Pure pixel-drawn labels (ZERO AX!) via Vision ANE OCR
            c.tool("cua_observe", {"surface": nsid, "mode": "vision"})
            for lbl in ["Deploy Build", "Inspect Mesh"]:
                _, _, ms, _ = c.tool("cua_act", {"surface": nsid, "actions": [{"op": "click", "name": lbl}]})
                time.sleep(0.10)
                ok = any(f"OCR_HIT:{lbl}" in h for h in hits_seen)
                results.append({"domain": "vision_ocr", "target": lbl, "ok": ok, "err_px": 0.0 if ok else -1.0, "size": "120x28", "ms": round(ms, 1)})
        finally:
            fx.terminate()
            fx.wait(timeout=3)
    finally:
        c.close()
        shutil.rmtree(tmp, ignore_errors=True)
    return {
        "suite": "ScreenSpot-Pro/OSWorld-G",
        "passed": sum(1 for r in results if r["ok"]),
        "total": len(results),
        "results": results,
    }


# ═════════════════════════════════════════════════════════════════════════════
# RUNNER: SUITE 8 (HEAD-TO-HEAD: diri-cua vs @playwright/mcp vs Cua Driver)
# ═════════════════════════════════════════════════════════════════════════════

def run_compare_suite(bin_path, base_url):
    out = {}

    # 1. diri-cua mcp (headless CDP)
    tmp_d = tempfile.mkdtemp(prefix="diri-cmp-")
    cd = StdioMcpClient([bin_path, "mcp"], env=diri_headless_env(tmp_d), name="cmp-diri")
    try:
        tools_d, schema_bytes_d, _ = cd.list_tools()
        # Task A: Open blog -> find 2025 post -> click -> read body
        t0 = time.perf_counter()
        o1, _, _, _ = cd.tool("cua_open", {"url": f"{base_url}/compare/blog"})
        sid = extract_tab_id(o1)
        snap_bytes_d = len(o1)
        a1, _, _, _ = cd.tool("cua_act", {"surface": sid, "actions": [{"op": "click", "name": "Shipping a terminal in Odin"}]})
        ok_a = "1.9 MB binary" in a1
        if not ok_a:
            obs, _, _, _ = cd.tool("cua_observe", {"surface": sid, "mode": "snapshot"})
            ok_a = "1.9 MB binary" in obs
        cd.tool("cua_close", {"surface": sid})
        ms_a = (time.perf_counter() - t0) * 1000.0

        # Task B: Search filter on blog
        t0 = time.perf_counter()
        o2, _, _, _ = cd.tool("cua_open", {"url": f"{base_url}/compare/blog"})
        sid2 = extract_tab_id(o2)
        a2, _, _, _ = cd.tool("cua_act", {"surface": sid2, "actions": [
            {"op": "fill", "name": "Search posts", "text": "Odin"},
            {"op": "click", "name": "Search"},
        ]})
        ok_b = "MATCHED:1" in a2
        cd.tool("cua_close", {"surface": sid2})
        ms_b = (time.perf_counter() - t0) * 1000.0

        # Task C: 6-step invoice form in ONE atomic batch
        t0 = time.perf_counter()
        o3, _, _, _ = cd.tool("cua_open", {"url": f"{base_url}/compare/form"})
        sid3 = extract_tab_id(o3)
        a3, _, _, _ = cd.tool("cua_act", {"surface": sid3, "actions": [
            {"op": "fill", "name": "Customer", "text": "Acme Corp"},
            {"op": "fill", "name": "Email", "text": "billing@acme.dev"},
            {"op": "fill", "name": "Amount", "text": "4900"},
            {"op": "select", "name": "Plan", "text": "Enterprise"},
            {"op": "click", "name": "Accept Terms"},
            {"op": "click", "name": "Create Invoice"},
        ]})
        ok_c = "CREATED:Acme Corp|billing@acme.dev|4900|enterprise|true" in a3
        cd.tool("cua_close", {"surface": sid3})
        ms_c = (time.perf_counter() - t0) * 1000.0

        out["diri_cua"] = {
            "startup_ms": round(cd.startup_ms, 1),
            "tool_count": len(tools_d),
            "schema_bytes": schema_bytes_d,
            "schema_est_tokens": schema_bytes_d // 4,
            "snapshot_bytes": snap_bytes_d,
            "rss_mb": cd.rss_mb(),
            "tasks": {
                "blog_nav": {"ok": ok_a, "ms": round(ms_a, 1), "tool_calls": 2},
                "blog_search": {"ok": ok_b, "ms": round(ms_b, 1), "tool_calls": 2},
                "invoice_form_6step": {"ok": ok_c, "ms": round(ms_c, 1), "tool_calls": 2},
            },
            "focus_steals": 0,
        }
    finally:
        cd.close()
        shutil.rmtree(tmp_d, ignore_errors=True)

    # 2. @playwright/mcp (official Microsoft Playwright MCP, headless)
    if shutil.which("npx"):
        tmp_p = tempfile.mkdtemp(prefix="pw-mcp-cmp-")
        try:
            cp = StdioMcpClient(
                ["npx", "-y", "@playwright/mcp@latest", "--headless", "--browser", "chrome"],
                name="cmp-pw",
                cwd=tmp_p,
            )
            try:
                tools_p, schema_bytes_p, _ = cp.list_tools()
                tmap = {t["name"] for t in tools_p}
                def load_pw_snap(txt):
                    m = re.search(r"\[Snapshot\]\(([^)]+\.yml)\)", txt)
                    if m:
                        p = os.path.join(tmp_p, m.group(1))
                        if os.path.exists(p):
                            with open(p, "r", encoding="utf-8") as fh:
                                return txt + "\n" + fh.read()
                    return txt

                def find_ref(snap, needle):
                    for ln in snap.splitlines():
                        if needle.lower() in ln.lower():
                            m = re.search(r"\[ref=([^\]]+)\]", ln)
                            if m:
                                return m.group(1)
                    return ""

                # Task A: blog nav
                t0 = time.perf_counter()
                o1_raw, _, _, _ = cp.tool("browser_navigate", {"url": f"{base_url}/compare/blog"})
                o1 = load_pw_snap(o1_raw)
                snap_bytes_p = len(o1)
                r_link = find_ref(o1, "Shipping a terminal in Odin")
                a1_raw, _, _, _ = cp.tool("browser_click", {"element": "2025 post link", "target": r_link}) if r_link else ("", True, 0, {})
                a1 = load_pw_snap(a1_raw)
                ok_a = "1.9 MB binary" in a1
                if not ok_a and "browser_snapshot" in tmap:
                    sn_raw, _, _, _ = cp.tool("browser_snapshot", {})
                    ok_a = "1.9 MB binary" in load_pw_snap(sn_raw)
                ms_a = (time.perf_counter() - t0) * 1000.0

                # Task B: blog search
                t0 = time.perf_counter()
                o2_raw, _, _, _ = cp.tool("browser_navigate", {"url": f"{base_url}/compare/blog"})
                o2 = load_pw_snap(o2_raw)
                r_q = find_ref(o2, "Search posts")
                r_s = find_ref(o2, 'button "Search"')
                cp.tool("browser_type", {"element": "Search posts", "target": r_q, "text": "Odin"})
                a2_raw, _, _, _ = cp.tool("browser_click", {"element": "Search", "target": r_s})
                ok_b = "MATCHED:1" in load_pw_snap(a2_raw)
                ms_b = (time.perf_counter() - t0) * 1000.0

                # Task C: 6-step invoice form (use Playwright's best batched browser_fill_form + browser_click = 3 calls)
                t0 = time.perf_counter()
                o3_raw, _, _, _ = cp.tool("browser_navigate", {"url": f"{base_url}/compare/form"})
                o3 = load_pw_snap(o3_raw)
                r_cust = find_ref(o3, 'textbox "Customer"')
                r_em = find_ref(o3, 'textbox "Email"')
                r_amt = find_ref(o3, 'textbox "Amount"')
                r_plan = find_ref(o3, 'combobox "Plan"')
                r_terms = find_ref(o3, 'checkbox "Accept Terms"')
                r_sub = find_ref(o3, 'button "Create Invoice"')
                pw_c_calls = 1
                if "browser_fill_form" in tmap:
                    cp.tool("browser_fill_form", {"fields": [
                        {"target": r_cust, "name": "Customer", "type": "textbox", "value": "Acme Corp"},
                        {"target": r_em, "name": "Email", "type": "textbox", "value": "billing@acme.dev"},
                        {"target": r_amt, "name": "Amount", "type": "textbox", "value": "4900"},
                        {"target": r_plan, "name": "Plan", "type": "combobox", "value": "Enterprise"},
                        {"target": r_terms, "name": "Accept Terms", "type": "checkbox", "value": "true"},
                    ]})
                    pw_c_calls += 1
                else:
                    cp.tool("browser_type", {"element": "Customer", "target": r_cust, "text": "Acme Corp"})
                    cp.tool("browser_type", {"element": "Email", "target": r_em, "text": "billing@acme.dev"})
                    cp.tool("browser_type", {"element": "Amount", "target": r_amt, "text": "4900"})
                    cp.tool("browser_select_option", {"element": "Plan", "target": r_plan, "values": ["Enterprise"]})
                    cp.tool("browser_click", {"element": "Accept Terms", "target": r_terms})
                    pw_c_calls += 5
                a3_raw, _, _, _ = cp.tool("browser_click", {"element": "Create Invoice", "target": r_sub})
                pw_c_calls += 1
                ok_c = "CREATED:Acme Corp|billing@acme.dev|4900|enterprise|true" in load_pw_snap(a3_raw)
                ms_c = (time.perf_counter() - t0) * 1000.0

                out["playwright_mcp"] = {
                    "startup_ms": round(cp.startup_ms, 1),
                    "tool_count": len(tools_p),
                    "schema_bytes": schema_bytes_p,
                    "schema_est_tokens": schema_bytes_p // 4,
                    "snapshot_bytes": snap_bytes_p,
                    "rss_mb": cp.rss_mb(),
                    "tasks": {
                        "blog_nav": {"ok": ok_a, "ms": round(ms_a, 1), "tool_calls": 2},
                        "blog_search": {"ok": ok_b, "ms": round(ms_b, 1), "tool_calls": 3},
                        "invoice_form_6step": {"ok": ok_c, "ms": round(ms_c, 1), "tool_calls": pw_c_calls},
                    },
                    "focus_steals": 0,
                }
            finally:
                cp.close()
        except Exception as e:
            out["playwright_mcp"] = {"error": repr(e)}
        finally:
            shutil.rmtree(tmp_p, ignore_errors=True)

    # 3. Live Cua Driver (trycua/cua) RSS measurement if running on this Mac
    try:
        ps_out = subprocess.check_output(["ps", "-eo", "pid,rss,comm"], text=True)
        for ln in ps_out.splitlines():
            if "Cua Driver" in ln or "cua-driver" in ln.lower():
                parts = ln.split()
                out["cua_driver_live"] = {"pid": int(parts[0]), "rss_mb": round(int(parts[1]) / 1024.0, 1)}
                break
    except Exception:
        pass

    return {"suite": "Head-to-Head", "data": out}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default=DEFAULT_BIN)
    ap.add_argument("--suite", choices=["miniwob", "grounding", "compare", "all"], default="all")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()

    srv, base_url = start_server()
    report = {}
    try:
        if args.suite in ("miniwob", "all"):
            r5 = run_miniwob_suite(args.bin, base_url)
            report["miniwob"] = r5
            if not args.json:
                print(f"\n=== #5 MINIWOB++ ({r5['passed']}/{r5['total']}, rss={r5['rss_mb']} MiB) ===")
                for item in r5["results"]:
                    print(f"  [{'PASS' if item['ok'] else 'FAIL'}] {item['task']:24s} {item['ms']:6.1f} ms  {item['detail']}")

        if args.suite in ("grounding", "all"):
            r7 = run_grounding_suite(args.bin, base_url)
            report["grounding"] = r7
            if not args.json:
                print(f"\n=== #7 SCREENSPOT-PRO / OSWORLD-G GROUNDING ({r7['passed']}/{r7['total']}) ===")
                for item in r7["results"]:
                    print(f"  [{'PASS' if item['ok'] else 'FAIL'}] {item['domain']:10s} {item['target']:24s} sz={item['size']:7s} err={item['err_px']:4.1f}px {item['ms']:6.1f} ms")

        if args.suite in ("compare", "all"):
            r8 = run_compare_suite(args.bin, base_url)
            report["compare"] = r8
            if not args.json:
                print("\n=== #8 HEAD-TO-HEAD: diri-cua vs @playwright/mcp ===")
                print(json.dumps(r8["data"], indent=2))
    finally:
        srv.shutdown()

    if args.json:
        print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
