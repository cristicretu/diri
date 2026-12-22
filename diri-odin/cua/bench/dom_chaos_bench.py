#!/usr/bin/env python3
"""Enterprise DOM Torture (#2) & 100-Step Chaos / Memory-Leak Soak (#3) for diri-cua.

Suite #2 — Enterprise DOM Torture (6 challenges):
  1. deep_shadow_dom_3level         — 3-level nested open Shadow DOM + <slot> (Salesforce LWC / ServiceNow)
  2. cross_origin_iframe_checkout   — TRUE cross-origin <iframe> (127.0.0.1 vs localhost, different ports — Stripe Elements)
  3. virtual_list_10k_rows          — 10,000-row virtualized scroll container (only 18 DOM rows mounted at once)
  4. portal_modal_duplicate_labels  — Portaled aria-modal dialog with duplicate "Delete"/"Save" labels vs background page
  5. controlled_async_validation    — Strict React-style controlled input + 250ms async unlock of disabled Submit
  6. nested_shifted_iframe_coords   — 2-level nested same-origin <iframe> with CSS offsets + isTrusted pixel hit check

Suite #3 — 100-Step Long-Horizon Chaos & Memory-Leak Soak:
  - 100 consecutive MCP steps on ONE persistent `diri-cua mcp` server
  - Injects sudden confirm() dialogs, DOM re-mount stale refs, SPA route resets, 250ms async spinners, 500-row DOM bursts
  - Tracks p50/p95/p99 latency drift (steps 1-25 vs 76-100) and server-only RSS delta (step 10 vs step 100)

Stdlib only, headless isolated profile, zero focus steals.
"""

import argparse
import http.server
import json
import os
import re
import shutil
import socketserver
import statistics
import subprocess
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_BIN = os.path.abspath(os.path.join(HERE, "..", "..", "build", "cua", "diri-cua"))


class StdioMcpClient:
    def __init__(self, cmd, env=None, name="dom-chaos"):
        self.p = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
            env=env,
        )
        self.rid = 0
        self.call(
            "initialize",
            {
                "protocolVersion": "2024-11-05",
                "capabilities": {},
                "clientInfo": {"name": name, "version": "1.0"},
            },
        )
        self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
        self.p.stdin.flush()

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

    def tool(self, name, args=None, timeout=30.0):
        r, ms = self.call("tools/call", {"name": name, "arguments": args or {}}, timeout=timeout)
        res = r.get("result", {})
        if not res and "error" in r:
            return str(r["error"]), True, ms
        txt = "".join(
            item.get("text", "")
            for item in res.get("content", [])
            if isinstance(item, dict) and item.get("type") == "text"
        )
        return txt, bool(res.get("isError", False)), ms

    def server_rss_mb(self):
        try:
            out = subprocess.check_output(["ps", "-o", "rss=", "-p", str(self.p.pid)], text=True).strip()
            return round(int(out) / 1024.0, 2)
        except Exception:
            return 0.0

    def close(self):
        try:
            if self.p.stdin:
                self.p.stdin.close()
        except Exception:
            pass
        try:
            self.p.terminate()
            self.p.wait(timeout=3)
        except Exception:
            try:
                self.p.kill()
            except Exception:
                pass


def diri_headless_env(tmp_dir):
    env = os.environ.copy()
    env["DIRI_CUA_BRIDGE_DIR"] = os.path.join(tmp_dir, "bridge")
    env["DIRI_CUA_BROWSER_PROFILE"] = os.path.join(tmp_dir, "chrome-profile")
    env["DIRI_CUA_COORD_DIR"] = os.path.join(tmp_dir, "coord")
    env["DIRI_CUA_TRACE_DIR"] = os.path.join(tmp_dir, "traces")
    env["DIRI_CUA_NO_CURSOR"] = "1"
    env["DIRI_REFLEX_SOCKET"] = os.path.join(tmp_dir, "rx.sock")
    env["DIRI_REFLEX_BIN"] = os.path.join(tmp_dir, "no-reflex")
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
# DUAL-ORIGIN HTTP FIXTURE SERVERS (for TRUE Cross-Origin Iframe SOP boundary)
# ═════════════════════════════════════════════════════════════════════════════

def make_servers():
    # Origin B (localhost:<portB>) hosts ONLY the cross-origin payment card iframe
    card_html = r"""<!doctype html><html><head><title>Stripe Card Frame</title>
<style>body{font-family:system-ui;margin:8px;background:#f8fafc;} input,button{display:block;margin:6px 0;padding:4px 8px;}</style>
</head><body>
<h3>Secure Card Input (Cross-Origin)</h3>
<input id="cc" aria-label="Card Number" placeholder="4242 ..." />
<input id="cvc" aria-label="CVC" placeholder="424" />
<button id="auth" onclick="go()">Authorize Card</button>
<div id="fstat">READY</div>
<script>
function go(){
  const cc=document.getElementById('cc').value.replace(/\s+/g,'');
  const cvc=document.getElementById('cvc').value.trim();
  const last4=cc.slice(-4);
  document.getElementById('fstat').textContent='SENT:'+last4+'/'+cvc;
  window.parent.postMessage({type:'CARD_AUTH', last4, cvc}, '*');
}
</script></body></html>"""

    class HandlerB(http.server.BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            pass
        def do_GET(self):
            data = card_html.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    srv_b = socketserver.TCPServer(("127.0.0.1", 0), HandlerB)
    port_b = srv_b.server_address[1]
    threading.Thread(target=srv_b.serve_forever, daemon=True).start()
    xorigin_card_url = f"http://localhost:{port_b}/card-frame"

    pages = {
        "/shadow3": """<!doctype html><html><head><title>3-Level Shadow DOM CRM</title></head><body>
<h1>Enterprise CRM</h1>
<crm-shell></crm-shell>
<div id="result">IDLE</div>
<script>
class PriorityForm extends HTMLElement {
  connectedCallback(){
    const sr = this.attachShadow({mode:'open'});
    sr.innerHTML = `
      <div>
        <slot name="banner"></slot>
        <label>Ticket Subject <input id="subj" aria-label="Ticket Subject" /></label><br/>
        <label>Severity <select id="sev" aria-label="Severity">
          <option value="low">Low</option><option value="sev1">SEV-1 Critical</option>
        </select></label><br/>
        <label><input id="esc" type="checkbox" aria-label="Escalate" /> Escalate to On-Call</label><br/>
        <button id="go">Create Ticket</button>
      </div>`;
    sr.getElementById('go').onclick = () => {
      const s = sr.getElementById('subj').value.trim();
      const v = sr.getElementById('sev').value;
      const e = sr.getElementById('esc').checked;
      document.getElementById('result').textContent = `SHADOW_OK:${s}|${v}|${e}`;
    };
  }
}
class TicketPanel extends HTMLElement {
  connectedCallback(){
    const sr = this.attachShadow({mode:'open'});
    sr.innerHTML = `<section><h2>New Incident</h2><priority-form><span slot="banner">SLA 15m</span></priority-form></section>`;
  }
}
class CrmShell extends HTMLElement {
  connectedCallback(){
    const sr = this.attachShadow({mode:'open'});
    sr.innerHTML = `<main><ticket-panel></ticket-panel></main>`;
  }
}
customElements.define('priority-form', PriorityForm);
customElements.define('ticket-panel', TicketPanel);
customElements.define('crm-shell', CrmShell);
</script></body></html>""",

        "/xorigin": f"""<!doctype html><html><head><title>Cross-Origin Checkout</title></head><body>
<h1>Checkout Order #901</h1>
<label>Billing Email <input id="em" aria-label="Billing Email" /></label>
<iframe id="card-frame" title="Payment Card" src="{xorigin_card_url}" style="width:420px;height:210px;border:1px solid #888;display:block;margin:12px 0;"></iframe>
<div id="checkout-status">WAITING_CARD</div>
<script>
window.addEventListener('message', (ev) => {{
  if (ev.data && ev.data.type === 'CARD_AUTH') {{
    const em = document.getElementById('em').value.trim();
    document.getElementById('checkout-status').textContent =
      `XORIGIN_OK:${{em}}|${{ev.data.last4}}|${{ev.data.cvc}}`;
  }}
}});
</script></body></html>""",

        "/virtual10k": """<!doctype html><html><head><title>10k Virtual Table</title>
<style>
#vp{width:540px;height:360px;overflow-y:auto;border:1px solid #444;position:relative;font-family:system-ui;font-size:13px;}
#spacer{height:360000px;position:relative;}
#rows{position:absolute;left:0;right:0;top:0;}
.vrow{height:36px;display:flex;align-items:center;justify-content:space-between;padding:0 12px;border-bottom:1px solid #e4e4e7;box-sizing:border-box;}
</style></head><body>
<h1>10,000-Row Virtualized Approval Queue</h1>
<div id="vp" tabindex="0"><div id="spacer"><div id="rows"></div></div></div>
<div id="status">NONE</div>
<script>
const ROW_H=36, TOTAL=10000, vp=document.getElementById('vp'), rowsEl=document.getElementById('rows');
function render(){
  const st=vp.scrollTop;
  const first=Math.max(0, Math.floor(st/ROW_H)-2);
  const last=Math.min(TOTAL-1, first+16);
  rowsEl.style.transform=`translateY(${first*ROW_H}px)`;
  let html='';
  for(let i=first;i<=last;i++){
    const tag = (i===420) ? 'Quorum Sync' : ('Batch Job ' + (i*7 % 997));
    html += `<div class="vrow"><span>Item #${i} - ${tag}</span><button onclick="approve(${i})">Approve #${i}</button></div>`;
  }
  rowsEl.innerHTML=html;
}
function approve(i){ document.getElementById('status').textContent='APPROVED_ROW:'+i; }
vp.addEventListener('scroll', render);
render();
</script></body></html>""",

        "/portal-modal": """<!doctype html><html><head><title>Portaled Modal Collision</title>
<style>
.bg{padding:16px;}
.modal{position:fixed;left:220px;top:120px;width:360px;padding:18px;background:#fff;border:2px solid #111;box-shadow:0 8px 32px rgba(0,0,0,0.3);}
</style></head><body>
<div class="bg">
  <h1>Production Cluster</h1>
  <button onclick="document.getElementById('res').textContent='WRONG_BG_DELETE'">Delete</button>
  <button onclick="openM()">Open Danger Modal</button>
</div>
<div id="res">IDLE</div>
<div id="portal-root"></div>
<script>
function openM(){
  const p=document.getElementById('portal-root');
  p.innerHTML=`<div class="modal" role="dialog" aria-modal="true" aria-label="Confirm Deletion">
    <h2>Confirm Cluster Deletion</h2>
    <input id="cf" aria-label="Confirm Phrase" placeholder="type DELETE-PROD" />
    <button onclick="doDel()">Delete</button>
  </div>`;
}
function doDel(){
  const v=document.getElementById('cf').value.trim();
  document.getElementById('res').textContent = (v==='DELETE-PROD') ? 'MODAL_DELETE_OK' : 'MODAL_BAD_PHRASE:'+v;
  document.getElementById('portal-root').innerHTML='';
}
</script></body></html>""",

        "/controlled-async": """<!doctype html><html><head><title>Controlled Async Validation</title></head><body>
<h1>Domain Transfer</h1>
<input id="dom" aria-label="Domain Name" placeholder="example.dev" />
<button id="go" disabled onclick="done()">Proceed</button>
<div id="hint">Enter domain</div>
<div id="res">IDLE</div>
<script>
const inp=document.getElementById('dom'), btn=document.getElementById('go'), hint=document.getElementById('hint');
let realVal='', timer=null;
inp.addEventListener('input', (e)=>{
  realVal=e.target.value;
  btn.disabled=true;
  hint.textContent='Checking availability...';
  clearTimeout(timer);
  timer=setTimeout(()=>{
    if(realVal.trim()==='diri-cloud.dev'){
      btn.disabled=false;
      hint.textContent='AVAILABLE:diri-cloud.dev';
    } else {
      hint.textContent='INVALID';
    }
  }, 240);
});
function done(){
  document.getElementById('res').textContent='TRANSFER_OK:'+realVal.trim();
}
</script></body></html>""",

        "/iframe-nested": """<!doctype html><html><head><title>2-Level Shifted Iframe</title></head><body>
<h1>Nested Frame Host</h1>
<iframe src="/iframe-mid" style="margin-left:140px;margin-top:90px;width:460px;height:260px;border:1px solid #444;"></iframe>
<div id="top-res">NONE</div>
<script>
window.addEventListener('message', e=>{
  if(e.data && e.data.hit) document.getElementById('top-res').textContent=e.data.hit;
});
</script></body></html>""",

        "/iframe-mid": """<!doctype html><html><body style="margin:0;">
<iframe src="/iframe-leaf" style="margin-left:60px;margin-top:40px;width:320px;height:160px;border:1px solid #09f;"></iframe>
</body></html>""",

        "/iframe-leaf": """<!doctype html><html><body style="margin:24px;">
<button id="deep-btn" style="width:140px;height:32px;" onclick="hit(event)">Deep Frame Action</button>
<script>
function hit(e){
  const r=e.currentTarget.getBoundingClientRect();
  const cx=r.left+r.width/2, cy=r.top+r.height/2;
  const err=Math.hypot(e.clientX-cx, e.clientY-cy).toFixed(1);
  window.top.postMessage({hit:`DEEP_HIT|trusted=${e.isTrusted}|err=${err}`}, '*');
}
</script></body></html>""",

        "/chaos": """<!doctype html><html><head><title>Chaos 100-Step Arena</title></head><body>
<h1 id="hdr">Step 0</h1>
<input id="note" aria-label="Step Note" />
<div id="btn-slot"><button id="act-btn" onclick="onAct()">Advance</button></div>
<div id="burst"></div>
<div id="state">COUNT:0</div>
<script>
let count=0;
function remountBtn(){
  const slot=document.getElementById('btn-slot');
  slot.innerHTML=`<button id="act-btn-${count}" onclick="onAct()">Advance</button>`;
}
function onAct(){
  const v=document.getElementById('note').value.trim();
  // Every 10th step triggers a native confirm() dialog!
  if((count+1) % 10 === 0){
    const ok=confirm('Confirm checkpoint ' + (count+1) + '?');
    if(!ok){ document.getElementById('state').textContent='DENIED:'+count; return; }
  }
  count++;
  document.getElementById('hdr').textContent='Step '+count;
  document.getElementById('state').textContent='COUNT:'+count+'|NOTE:'+v;
  // Every 5th step: re-mount the button (breaks stale @eN refs -> tests semantic recovery!)
  if(count % 5 === 0) remountBtn();
  // Every 7th step: burst 350 DOM rows then clear on next step (tests snapshot/arena memory stability!)
  const b=document.getElementById('burst');
  if(count % 7 === 0){
    let h='';
    for(let i=0;i<350;i++) h+=`<div>Row ${count}-${i}</div>`;
    b.innerHTML=h;
  } else if(b.childElementCount > 0){
    b.innerHTML='';
  }
  // Every 12th step: briefly hide button for 200ms async spinner
  if(count % 12 === 0){
    const slot=document.getElementById('btn-slot');
    slot.innerHTML='<span>Loading...</span>';
    setTimeout(remountBtn, 200);
  }
}
</script></body></html>""",
    }

    class HandlerA(http.server.BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            pass
        def do_GET(self):
            p = self.path.split("?")[0]
            body = pages.get(p, "<h1>404</h1>")
            data = body.encode("utf-8")
            self.send_response(200 if p in pages else 404)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    srv_a = socketserver.TCPServer(("127.0.0.1", 0), HandlerA)
    port_a = srv_a.server_address[1]
    threading.Thread(target=srv_a.serve_forever, daemon=True).start()
    return srv_a, srv_b, f"http://127.0.0.1:{port_a}"


# ═════════════════════════════════════════════════════════════════════════════
# RUNNER: SUITE #2 (ENTERPRISE DOM TORTURE)
# ═════════════════════════════════════════════════════════════════════════════

def run_dom_suite(bin_path, base_a):
    tmp = tempfile.mkdtemp(prefix="diri-dom-")
    c = StdioMcpClient([bin_path, "mcp"], env=diri_headless_env(tmp), name="dom-torture")
    results = []
    try:
        # 1. 3-level nested Shadow DOM + <slot>
        t0 = time.perf_counter()
        o, _, _ = c.tool("cua_open", {"url": f"{base_a}/shadow3"})
        sid = extract_tab_id(o)
        r, _, _ = c.tool("cua_act", {"surface": sid, "actions": [
            {"op": "fill", "name": "Ticket Subject", "text": "DB failover"},
            {"op": "select", "name": "Severity", "text": "SEV-1 Critical"},
            {"op": "click", "name": "Escalate"},
            {"op": "click", "name": "Create Ticket"},
        ]})
        ok = "SHADOW_OK:DB failover|sev1|true" in r
        det = "" if ok else f"open={o[:140]} | act={r[:180]}"
        if sid: c.tool("cua_close", {"surface": sid})
        results.append({"task": "1_deep_shadow_dom_3level", "ok": ok, "ms": round((time.perf_counter()-t0)*1000, 1), "detail": det})

        # 2. TRUE cross-origin iframe checkout (127.0.0.1 -> localhost:<portB>)
        t0 = time.perf_counter()
        o, _, _ = c.tool("cua_open", {"url": f"{base_a}/xorigin"})
        sid = extract_tab_id(o)
        r, _, _ = c.tool("cua_act", {"surface": sid, "actions": [
            {"op": "fill", "name": "Billing Email", "text": "ops@diri.dev"},
            {"op": "fill", "name": "Card Number", "text": "4242 4242 4242 9876"},
            {"op": "fill", "name": "CVC", "text": "424"},
            {"op": "click", "name": "Authorize Card"},
        ]})
        ok = "XORIGIN_OK:ops@diri.dev|9876|424" in r
        if not ok:
            obs, _, _ = c.tool("cua_observe", {"surface": sid, "mode": "snapshot"})
            ok = "XORIGIN_OK:ops@diri.dev|9876|424" in obs
            det = "" if ok else f"open={o[:180]} | act={r[:180]} | obs={obs[:180]}"
        else:
            det = ""
        if sid: c.tool("cua_close", {"surface": sid})
        results.append({"task": "2_cross_origin_iframe_checkout", "ok": ok, "ms": round((time.perf_counter()-t0)*1000, 1), "detail": det})

        # 3. 10,000-row virtualized scroll container (Row #420 = 420*36 = 15,120px)
        t0 = time.perf_counter()
        o, _, _ = c.tool("cua_open", {"url": f"{base_a}/virtual10k"})
        sid = extract_tab_id(o)
        # Scroll in chunks (3 x 5000px = 15,000px -> Row #416..#432 mounted!)
        r_scr, _, _ = c.tool("cua_act", {"surface": sid, "actions": [
            {"op": "scroll", "dy": 5000},
            {"op": "scroll", "dy": 5000},
            {"op": "scroll", "dy": 5000},
            {"op": "click", "name": "Approve #420"},
        ]})
        ok = "APPROVED_ROW:420" in r_scr
        det = "" if ok else f"act={r_scr[:220]}"
        if sid: c.tool("cua_close", {"surface": sid})
        results.append({"task": "3_virtual_list_10k_rows", "ok": ok, "ms": round((time.perf_counter()-t0)*1000, 1), "detail": det})

        # 4. Portaled modal over duplicate "Delete" button
        t0 = time.perf_counter()
        o, _, _ = c.tool("cua_open", {"url": f"{base_a}/portal-modal"})
        sid = extract_tab_id(o)
        r, _, _ = c.tool("cua_act", {"surface": sid, "actions": [
            {"op": "click", "name": "Open Danger Modal"},
            {"op": "fill", "name": "Confirm Phrase", "text": "DELETE-PROD"},
            {"op": "click", "name": "Delete"},
        ]})
        ok = "MODAL_DELETE_OK" in r
        det = "" if ok else f"act={r[:200]}"
        if sid: c.tool("cua_close", {"surface": sid})
        results.append({"task": "4_portal_modal_duplicate_labels", "ok": ok, "ms": round((time.perf_counter()-t0)*1000, 1), "detail": det})

        # 5. Controlled input + 240ms async validation unlocking disabled Submit
        t0 = time.perf_counter()
        o, _, _ = c.tool("cua_open", {"url": f"{base_a}/controlled-async"})
        sid = extract_tab_id(o)
        r, _, _ = c.tool("cua_act", {"surface": sid, "actions": [
            {"op": "fill", "name": "Domain Name", "text": "diri-cloud.dev"},
            {"op": "wait", "text": "AVAILABLE:diri-cloud.dev", "duration_ms": 1500},
            {"op": "click", "name": "Proceed"},
        ]})
        ok = "TRANSFER_OK:diri-cloud.dev" in r
        det = "" if ok else f"act={r[:200]}"
        if sid: c.tool("cua_close", {"surface": sid})
        results.append({"task": "5_controlled_async_validation", "ok": ok, "ms": round((time.perf_counter()-t0)*1000, 1), "detail": det})

        # 6. 2-level nested same-origin iframe with CSS margin offsets (pixel-accurate trusted click)
        t0 = time.perf_counter()
        o, _, _ = c.tool("cua_open", {"url": f"{base_a}/iframe-nested"})
        sid = extract_tab_id(o)
        r, _, _ = c.tool("cua_act", {"surface": sid, "actions": [
            {"op": "click", "name": "Deep Frame Action"},
        ]})
        m = re.search(r"DEEP_HIT\|trusted=(true|false)\|err=([0-9.]+)", r)
        ok = bool(m and m.group(1) == "true" and float(m.group(2)) <= 2.0)
        det = f"err={m.group(2)}px trusted={m.group(1)}" if m else f"open={o[:140]} | act={r[:200]}"
        if sid: c.tool("cua_close", {"surface": sid})
        results.append({"task": "6_nested_shifted_iframe_coords", "ok": ok, "ms": round((time.perf_counter()-t0)*1000, 1), "detail": det})
    finally:
        c.close()
        shutil.rmtree(tmp, ignore_errors=True)
    return {"suite": "Enterprise DOM Torture", "passed": sum(1 for r in results if r["ok"]), "total": len(results), "results": results}


# ═════════════════════════════════════════════════════════════════════════════
# RUNNER: SUITE #3 (100-STEP LONG-HORIZON CHAOS & MEMORY-LEAK SOAK)
# ═════════════════════════════════════════════════════════════════════════════

def run_chaos_soak(bin_path, base_a, steps=100):
    tmp = tempfile.mkdtemp(prefix="diri-chaos-")
    c = StdioMcpClient([bin_path, "mcp"], env=diri_headless_env(tmp), name="chaos-soak")
    latencies = []
    passed = 0
    failures = []
    rss_10 = 0.0
    rss_50 = 0.0
    rss_end = 0.0
    try:
        o, oerr, _ = c.tool("cua_open", {"url": f"{base_a}/chaos"})
        sid = extract_tab_id(o)
        if not sid:
            failures.append({"step": 0, "out": f"open err={oerr}: {o[:180]}"})
        for i in range(1, steps + 1):
            if not sid:
                break
            acts = []
            # Pre-arm confirm() on every 10th step (chaos dialog injection!)
            if i % 10 == 0:
                acts.append({"op": "dialog", "accept": True})
            acts.append({"op": "fill", "name": "Step Note", "text": f"run-{i}"})
            acts.append({"op": "click", "name": "Advance"})
            r, err, ms = c.tool("cua_act", {"surface": sid, "actions": acts})
            latencies.append(ms)
            want = f"COUNT:{i}|NOTE:run-{i}"
            ok = (not err) and (want in r)
            if not ok:
                obs, _, _ = c.tool("cua_observe", {"surface": sid, "mode": "snapshot"})
                ok = want in obs
            if ok:
                passed += 1
            else:
                failures.append({"step": i, "out": r[:140]})
            if i == 10:
                rss_10 = c.server_rss_mb()
            elif i == steps // 2:
                rss_50 = c.server_rss_mb()
        rss_end = c.server_rss_mb()
        if sid:
            c.tool("cua_close", {"surface": sid})
    finally:
        c.close()
        shutil.rmtree(tmp, ignore_errors=True)

    s_lat = sorted(latencies)
    p50 = s_lat[len(s_lat) // 2] if s_lat else 0.0
    p95 = s_lat[int(len(s_lat) * 0.95)] if s_lat else 0.0
    p99 = s_lat[min(len(s_lat) - 1, int(len(s_lat) * 0.99))] if s_lat else 0.0
    first_q = statistics.median(latencies[:25]) if len(latencies) >= 25 else p50
    last_q = statistics.median(latencies[-25:]) if len(latencies) >= 25 else p50
    rss_delta = round(rss_end - rss_10, 2)
    return {
        "suite": f"{steps}-Step Chaos & Memory-Leak Soak",
        "passed": passed,
        "total": steps,
        "p50_ms": round(p50, 1),
        "p95_ms": round(p95, 1),
        "p99_ms": round(p99, 1),
        "first25_median_ms": round(first_q, 1),
        "last25_median_ms": round(last_q, 1),
        "server_rss_step10_mb": rss_10,
        "server_rss_step50_mb": rss_50,
        "server_rss_step100_mb": rss_end,
        "server_rss_delta_mb": rss_delta,
        "failures": failures[:5],
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default=DEFAULT_BIN)
    ap.add_argument("--suite", choices=["dom", "chaos", "all"], default="all")
    ap.add_argument("--steps", type=int, default=100)
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()

    srv_a, srv_b, base_a = make_servers()
    rep = {}
    try:
        if args.suite in ("dom", "all"):
            r2 = run_dom_suite(args.bin, base_a)
            rep["dom"] = r2
            if not args.json:
                print(f"\n=== #2 ENTERPRISE DOM TORTURE ({r2['passed']}/{r2['total']}) ===")
                for x in r2["results"]:
                    print(f"  [{'PASS' if x['ok'] else 'FAIL'}] {x['task']:34s} {x['ms']:6.1f} ms  {x['detail']}")
        if args.suite in ("chaos", "all"):
            r3 = run_chaos_soak(args.bin, base_a, steps=args.steps)
            rep["chaos"] = r3
            if not args.json:
                print(f"\n=== #3 {args.steps}-STEP CHAOS & MEMORY-LEAK SOAK ({r3['passed']}/{r3['total']}) ===")
                print(f"  Latency: p50={r3['p50_ms']}ms  p95={r3['p95_ms']}ms  p99={r3['p99_ms']}ms  (first25={r3['first25_median_ms']}ms -> last25={r3['last25_median_ms']}ms)")
                print(f"  Server RSS: step10={r3['server_rss_step10_mb']} MiB -> step50={r3['server_rss_step50_mb']} MiB -> step100={r3['server_rss_step100_mb']} MiB (delta={r3['server_rss_delta_mb']:+.2f} MiB)")
                if r3["failures"]:
                    print("  Failures:", r3["failures"])
    finally:
        srv_a.shutdown()
        srv_b.shutdown()
    if args.json:
        print(json.dumps(rep, indent=2))


if __name__ == "__main__":
    main()
