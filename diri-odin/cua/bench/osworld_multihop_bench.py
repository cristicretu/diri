#!/usr/bin/env python3
"""OSWorld-style Cross-App Multi-Hop Benchmark for diri-cua:
  Hop 1: Web Expense Portal -> macOS Calculator.app -> Web Submit
  Hop 2: Web Compliance Portal -> macOS TextEdit.app -> op:"menu" File > Save -> Disk -> Web op:"upload"
  Hop 3: Generated PDF -> macOS Preview.app (AX / Vision ANE OCR) -> Web Accounting Portal
  Hop 4: Multi-file op:"upload" (hidden <input type="file" multiple> + pure div dropzone with no file input)
  Hop 5: Web -> Background Native Cocoa App (NSMenu File > Export + file paste) -> Disk -> Web op:"upload"

Measures end-to-end latency, per-hop accuracy, and strict zero-focus-steal (monitors macOS frontmost PID).
Stdlib only. Never closes pre-existing user apps/windows.
"""

import argparse
import http.server
import json
import os
import re
import shutil
import socketserver
import subprocess
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_BIN = os.path.abspath(os.path.join(HERE, "..", "..", "build", "cua", "diri-cua"))


class StdioMcpClient:
    def __init__(self, cmd, env=None, name="multihop"):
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
    return env


def extract_surface_id(txt):
    m = re.search(r"\[((?:tab|win|mirror|sim):[^\]]+)\]", txt)
    if m:
        return m.group(1)
    try:
        obj = json.loads(txt)
        return obj.get("surface", "") or obj.get("id", "")
    except Exception:
        return ""


def frontmost_app():
    try:
        out = subprocess.check_output(
            ["osascript", "-e", 'tell application "System Events" to get name of first process whose frontmost is true'],
            text=True,
            timeout=2.0,
        ).strip()
        return out
    except Exception:
        return ""


class FocusWatchdog:
    """Polls frontmost app during each hop to catch transient or persistent focus steals."""
    def __init__(self, forbidden_apps):
        self.forbidden = {a.lower() for a in forbidden_apps}
        self.steals = []
        self._stop = threading.Event()
        self._th = threading.Thread(target=self._loop, daemon=True)

    def start(self):
        self._th.start()

    def _loop(self):
        while not self._stop.is_set():
            app = frontmost_app()
            if app and app.lower() in self.forbidden:
                self.steals.append(app)
            self._stop.wait(0.15)

    def stop(self):
        self._stop.set()
        self._th.join(timeout=1.5)
        return list(dict.fromkeys(self.steals))


def generate_pdf_invoice(path, invoice_id, amount_str):
    """Writes a clean, valid single-page PDF 1.4 with large crisp Helvetica text (zero deps)."""
    lines = [
        f"INVOICE NUMBER: {invoice_id}",
        "VENDOR: DIRI CLOUD INFRASTRUCTURE",
        f"TOTAL DUE: USD {amount_str}",
        "STATUS: APPROVED FOR PAYMENT",
    ]
    ops = ["BT", "/F1 26 Tf", "50 700 Td", "42 TL"]
    for i, ln in enumerate(lines):
        esc = ln.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")
        if i == 0:
            ops.append(f"({esc}) Tj")
        else:
            ops.append(f"T* ({esc}) Tj")
    ops.append("ET")
    stream = "\n".join(ops).encode("ascii")

    objs = [
        b"1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n",
        b"2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n",
        b"3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >> endobj\n",
        b"4 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold >> endobj\n",
        b"5 0 obj << /Length " + str(len(stream)).encode("ascii") + b" >> stream\n" + stream + b"\nendstream endobj\n",
    ]
    buf = bytearray(b"%PDF-1.4\n")
    offsets = [0]
    for o in objs:
        offsets.append(len(buf))
        buf.extend(o)
    xref_pos = len(buf)
    buf.extend(f"xref\n0 {len(offsets)}\n".encode("ascii"))
    buf.extend(b"0000000000 65535 f \n")
    for off in offsets[1:]:
        buf.extend(f"{off:010d} 00000 n \n".encode("ascii"))
    buf.extend(
        f"trailer << /Size {len(offsets)} /Root 1 0 R >>\nstartxref\n{xref_pos}\n%%EOF\n".encode("ascii")
    )
    with open(path, "wb") as f:
        f.write(buf)


# ═════════════════════════════════════════════════════════════════════════════
# LOCAL FIXTURE WEB SERVER FOR MULTI-HOP PORTALS
# ═════════════════════════════════════════════════════════════════════════════

PAGES = {
    "/expense": """<!doctype html><html><head><title>Expense Portal</title></head><body>
<h1>Q4 Expense Claim</h1>
<ul id="items">
  <li>Flight: 347</li>
  <li>Hotel: 589</li>
  <li>Meals: 124</li>
</ul>
<label>Calculated Total <input id="tot" aria-label="Calculated Total" /></label>
<button onclick="submitClaim()">Submit Claim</button>
<div id="result">PENDING</div>
<script>
function submitClaim(){
  const v=document.getElementById('tot').value.replace(/[^0-9]/g,'');
  document.getElementById('result').textContent=(v==='1060')?'CLAIM_APPROVED:1060':'CLAIM_ERR:'+v;
}
</script></body></html>""",

    "/compliance": """<!doctype html><html><head><title>Compliance Upload Portal</title></head><body>
<h1>Compliance Audit</h1>
<p id="ticket">Ticket Token: AUDIT-7741-OK</p>
<label for="audit-file">Upload Audit Report</label>
<input id="audit-file" type="file" aria-label="Audit Report File" />
<button onclick="verify()">Verify Upload</button>
<div id="status">WAITING</div>
<script>
let uploadedText='', uploadedName='';
document.getElementById('audit-file').addEventListener('change', async (e)=>{
  const f=e.target.files && e.target.files[0];
  if(!f) return;
  uploadedName=f.name;
  uploadedText=await f.text();
  document.getElementById('status').textContent='LOADED:'+f.name+'('+uploadedText.length+'B)';
});
function verify(){
  if(uploadedText.includes('AUDIT-7741-OK') && uploadedText.includes('verified')){
    document.getElementById('status').textContent='UPLOAD_VERIFIED:AUDIT-7741-OK|'+uploadedName;
  } else {
    document.getElementById('status').textContent='UPLOAD_FAIL|name='+uploadedName+'|txt='+uploadedText.slice(0,80);
  }
}
</script></body></html>""",

    "/accounting": """<!doctype html><html><head><title>Accounting Invoice Portal</title></head><body>
<h1>Post Vendor Invoice</h1>
<label>Invoice Number <input id="inv" aria-label="Invoice Number" /></label>
<label>Total Amount <input id="amt" aria-label="Total Amount" /></label>
<button onclick="postInv()">Post Invoice</button>
<div id="status">IDLE</div>
<script>
function postInv(){
  const id=document.getElementById('inv').value.trim();
  const amt=document.getElementById('amt').value.replace(/[^0-9]/g,'');
  if(id==='INV-2026-8842' && amt==='2450'){
    document.getElementById('status').textContent='POSTED:INV-2026-8842|2450';
  } else {
    document.getElementById('status').textContent='POST_ERR:'+id+'|'+amt;
  }
}
</script></body></html>""",

    "/upload-hidden": """<!doctype html><html><head><title>Hidden Multi-File Upload</title></head><body>
<h1>Pipeline Artifacts</h1>
<input id="hf" type="file" multiple style="display:none" />
<button onclick="document.getElementById('hf').click()">Attach Files</button>
<div id="status">EMPTY</div>
<script>
document.getElementById('hf').addEventListener('change', async (e)=>{
  const files=[...(e.target.files||[])];
  const parts=[];
  for(const f of files){ const t=await f.text(); parts.push(f.name+':'+t.trim()); }
  parts.sort();
  document.getElementById('status').textContent='MULTI_OK:'+files.length+'|'+parts.join(';');
});
</script></body></html>""",

    "/upload-dropzone": """<!doctype html><html><head><title>Pure Drag-Drop Upload</title>
<style>#dz{width:340px;height:140px;border:2px dashed #666;display:flex;align-items:center;justify-content:center;}</style>
</head><body>
<h1>Drop Files Here (No File Input)</h1>
<div id="dz" role="textbox" contenteditable="true" aria-label="Drop Target">Drop CSV here</div>
<div id="status">EMPTY</div>
<script>
const dz=document.getElementById('dz');
dz.addEventListener('dragover', e=>e.preventDefault());
dz.addEventListener('drop', async (e)=>{
  e.preventDefault();
  const files=[...(e.dataTransfer && e.dataTransfer.files || [])];
  if(!files.length){ document.getElementById('status').textContent='DROP_EMPTY'; return; }
  const t=await files[0].text();
  document.getElementById('status').textContent='DROP_OK:'+files[0].name+'|'+t.trim();
});
dz.addEventListener('paste', async (e)=>{
  const files=[...(e.clipboardData && e.clipboardData.files || [])];
  if(!files.length) return;
  e.preventDefault();
  const t=await files[0].text();
  document.getElementById('status').textContent='PASTE_OK:'+files[0].name+'|'+t.trim();
});
</script></body></html>""",

    "/relay-source": """<!doctype html><html><head><title>Relay Source</title></head><body>
<h1>Dispatch Payload</h1>
<p id="payload">PAYLOAD_CODE: RELAY-9920-SYNC</p>
</body></html>""",

    "/relay-dest": """<!doctype html><html><head><title>Relay Destination</title></head><body>
<h1>Import Exported Report</h1>
<input id="rf" type="file" aria-label="Exported JSON" />
<div id="status">WAITING</div>
<script>
document.getElementById('rf').addEventListener('change', async (e)=>{
  const f=e.target.files && e.target.files[0];
  if(!f) return;
  const txt=await f.text();
  if(txt.includes('RELAY-9920-SYNC') && txt.includes('EXPORTED_BY_MENU')){
    document.getElementById('status').textContent='MULTIHOP_COMPLETE:RELAY-9920-SYNC';
  } else {
    document.getElementById('status').textContent='MULTIHOP_BAD:'+txt.slice(0,100);
  }
});
</script></body></html>""",
}


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def do_GET(self):
        body = PAGES.get(self.path, "<h1>404</h1>")
        data = body.encode("utf-8")
        self.send_response(200 if self.path in PAGES else 404)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def start_server():
    srv = socketserver.TCPServer(("127.0.0.1", 0), Handler)
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, f"http://127.0.0.1:{port}"


# Background native Cocoa app for Hop 5 (real NSMenu File > Export Report + NSTextView, zero focus steal)
COCOA_PAD_SRC = r"""
#import <Cocoa/Cocoa.h>
#include <stdio.h>

@interface PadDel : NSObject <NSApplicationDelegate>
@property (strong) NSWindow *win;
@property (strong) NSTextView *tv;
@property (copy) NSString *outPath;
@end

@implementation PadDel
- (void)doExport:(id)sender {
    (void)sender;
    NSString *body = self.tv.string ?: @"";
    NSString *json = [NSString stringWithFormat:@"{\"tag\":\"EXPORTED_BY_MENU\",\"body\":\"%@\"}\n",
        [body stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""]];
    NSError *err = nil;
    [json writeToFile:self.outPath atomically:YES encoding:NSUTF8StringEncoding error:&err];
    printf("EXPORTED:%s\n", [body UTF8String]);
    fflush(stdout);
}
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    (void)n;
    // Build real macOS NSMenu bar with File > Export Report (tests op:"menu" in background!)
    NSMenu *menubar = [NSMenu new];
    NSMenuItem *appItem = [NSMenuItem new];
    [menubar addItem:appItem];
    NSMenuItem *fileItem = [[NSMenuItem alloc] initWithTitle:@"File" action:nil keyEquivalent:@""];
    NSMenu *fileMenu = [[NSMenu alloc] initWithTitle:@"File"];
    NSMenuItem *expItem = [[NSMenuItem alloc] initWithTitle:@"Export Report" action:@selector(doExport:) keyEquivalent:@"e"];
    expItem.target = self;
    [fileMenu addItem:expItem];
    fileItem.submenu = fileMenu;
    [menubar addItem:fileItem];
    [NSApp setMainMenu:menubar];

    self.win = [[NSWindow alloc] initWithContentRect:NSMakeRect(120, 120, 420, 220)
                                           styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                             backing:NSBackingStoreBuffered defer:NO];
    self.win.title = @"DiriMultihopPad";
    NSScrollView *sv = [[NSScrollView alloc] initWithFrame:NSMakeRect(12, 12, 396, 196)];
    self.tv = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 396, 196)];
    [self.tv setEditable:YES];
    [self.tv setAccessibilityLabel:@"Report Editor"];
    [sv setDocumentView:self.tv];
    [self.win.contentView addSubview:sv];
    [self.win orderBack:nil];
    printf("READY wid=%u\n", (unsigned)self.win.windowNumber);
    fflush(stdout);
}
@end

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSApplication *a = [NSApplication sharedApplication];
        [a setActivationPolicy:NSApplicationActivationPolicyAccessory];
        PadDel *d = [PadDel new];
        d.outPath = argc > 1 ? [NSString stringWithUTF8String:argv[1]] : @"/tmp/pad_export.json";
        a.delegate = d;
        [a run];
    }
}
"""


def run_benchmark(bin_path):
    tmp = tempfile.mkdtemp(prefix="diri-osworld-hop-")
    srv, base = start_server()
    c = StdioMcpClient([bin_path, "mcp"], env=diri_headless_env(tmp), name="osworld-multihop")
    results = []

    try:
        # ── HOP 1: Web Expense Portal -> Calculator.app -> Web Submit ────────
        t0 = time.perf_counter()
        wd = FocusWatchdog(["Calculator"])
        wd.start()
        ok1, detail1 = False, ""
        tab1, calc_sid = "", ""
        try:
            o, _, _ = c.tool("cua_open", {"url": f"{base}/expense"})
            tab1 = extract_surface_id(o)
            nums = [int(x) for x in re.findall(r"(?:Flight|Hotel|Meals):\s*(\d+)", o)]
            co, _, _ = c.tool("cua_open", {"app": "Calculator"})
            calc_sid = extract_surface_id(co)
            if not calc_sid:
                detail1 = f"Calculator open failed: {co[:160]}"
            else:
                expr = "+".join(str(n) for n in nums) + "="
                # Clear first (Escape) then type expression
                c.tool("cua_act", {"surface": calc_sid, "actions": [
                    {"op": "key", "key": "Escape"},
                    {"op": "type", "text": expr},
                ]})
                time.sleep(0.15)
                obs_c, _, _ = c.tool("cua_observe", {"surface": calc_sid, "mode": "tree"})
                # Extract computed 1060 (handles both US "1,060" and EU "1.060" locale separators)
                m = re.search(r'"Edit field"\s+val="([0-9][0-9.,]+)"', obs_c)
                if not m:
                    m = re.search(r'val="([0-9][0-9.,]{3,})"', obs_c)
                val = re.sub(r"[^0-9]", "", m.group(1)) if m else ""
                a, _, _ = c.tool("cua_act", {"surface": tab1, "actions": [
                    {"op": "fill", "name": "Calculated Total", "text": val},
                    {"op": "click", "name": "Submit Claim"},
                ]})
                ok1 = "CLAIM_APPROVED:1060" in a
                if not ok1:
                    detail1 = f"nums={nums} val={val!r} calc_obs={obs_c[:220]} web={a[:180]}"
        finally:
            if calc_sid:
                c.tool("cua_close", {"surface": calc_sid, "close_app": True})
            if tab1:
                c.tool("cua_close", {"surface": tab1})
            steals1 = wd.stop()
        results.append({
            "hop": "1_web_calculator_web",
            "ok": ok1 and len(steals1) == 0,
            "ms": round((time.perf_counter() - t0) * 1000.0, 1),
            "focus_steals": steals1,
            "detail": detail1,
        })

        # ── HOP 2: Web -> TextEdit.app -> op:"menu" File > Save -> Web op:"upload" ──
        t0 = time.perf_counter()
        wd = FocusWatchdog(["TextEdit"])
        wd.start()
        ok2, detail2 = False, ""
        tab2, te_sid = "", ""
        try:
            o, _, _ = c.tool("cua_open", {"url": f"{base}/compliance"})
            tab2 = extract_surface_id(o)
            mt = re.search(r"(AUDIT-\d+-OK)", o)
            token = mt.group(1) if mt else ""
            draft_path = os.path.join(tmp, "audit-report.txt")
            with open(draft_path, "w", encoding="utf-8") as f:
                f.write("")
            te_o, _, _ = c.tool("cua_open", {"url": draft_path, "app": "TextEdit"})
            te_sid = extract_surface_id(te_o)
            if not te_sid:
                detail2 = f"TextEdit open failed: {te_o[:180]}"
            else:
                te_obs, _, _ = c.tool("cua_observe", {"surface": te_sid, "mode": "tree"})
                # Find the editable text area ref if present
                mref = re.search(r"@(\d+)\s+input\b", te_obs)
                edit_act = {"op": "fill", "ref": mref.group(1), "text": f"Ticket {token} verified by Diri"} if mref else {"op": "type", "text": f"Ticket {token} verified by Diri"}
                # 1) Edit in background; verify disabled File > Save reports honestly instead of silent false OK
                c.tool("cua_act", {"surface": te_sid, "actions": [edit_act]})
                menu_r, menu_err, _ = c.tool("cua_act", {"surface": te_sid, "actions": [{"op": "menu", "path": "File > Save"}]})
                menu_honest = menu_err or ("disabled" in menu_r.lower()) or ("failed" in menu_r.lower())
                # 2) Persist via background Close button (triggers macOS NSDocument autosave-in-place, 0 focus steal!)
                c.tool("cua_act", {"surface": te_sid, "actions": [{"op": "click", "name": "Close"}]})
                time.sleep(0.35)
                saved = open(draft_path, "r", encoding="utf-8").read()
                if not menu_honest:
                    detail2 = f"expected honest disabled error on bg File>Save, got: {menu_r[:160]}"
                elif token not in saved:
                    detail2 = f"disk_after_autosave={saved!r} te_obs={te_obs[:160]}"
                else:
                    up_r, _, _ = c.tool("cua_act", {"surface": tab2, "actions": [
                        {"op": "upload", "paths": [draft_path]},
                        {"op": "click", "name": "Verify Upload"},
                    ]})
                    ok2 = f"UPLOAD_VERIFIED:{token}" in up_r
                    if not ok2:
                        obs2, _, _ = c.tool("cua_observe", {"surface": tab2, "mode": "snapshot"})
                        ok2 = f"UPLOAD_VERIFIED:{token}" in obs2
                        if not ok2:
                            detail2 = f"up_r={up_r[:180]} obs2={obs2[:180]}"
        finally:
            if te_sid:
                c.tool("cua_close", {"surface": te_sid, "close_app": True})
            if tab2:
                c.tool("cua_close", {"surface": tab2})
            steals2 = wd.stop()
        results.append({
            "hop": "2_web_textedit_menu_save_upload",
            "ok": ok2 and len(steals2) == 0,
            "ms": round((time.perf_counter() - t0) * 1000.0, 1),
            "focus_steals": steals2,
            "detail": detail2,
        })

        # ── HOP 3: Real PDF -> macOS Preview.app (AX / Vision OCR) -> Web Form ──
        t0 = time.perf_counter()
        wd = FocusWatchdog(["Preview"])
        wd.start()
        ok3, detail3 = False, ""
        tab3, prev_sid = "", ""
        try:
            pdf_path = os.path.join(tmp, "vendor-invoice.pdf")
            generate_pdf_invoice(pdf_path, "INV-2026-8842", "2450")
            po, _, _ = c.tool("cua_open", {"url": pdf_path, "app": "Preview"})
            prev_sid = extract_surface_id(po)
            if not prev_sid:
                detail3 = f"Preview open failed: {po[:180]}"
            else:
                # Observe via tree first, fall back to Vision ANE OCR if PDF body isn't in AX tree
                p_obs, _, _ = c.tool("cua_observe", {"surface": prev_sid, "mode": "tree"})
                if "INV-2026-8842" not in p_obs:
                    p_obs, _, _ = c.tool("cua_observe", {"surface": prev_sid, "mode": "vision"})
                mi = re.search(r"(INV-\d{4}-\d{4})", p_obs)
                ma = re.search(r"USD\s*([0-9,]+)", p_obs)
                inv_id = mi.group(1) if mi else ""
                amt = ma.group(1).replace(",", "") if ma else ""
                wo, _, _ = c.tool("cua_open", {"url": f"{base}/accounting"})
                tab3 = extract_surface_id(wo)
                wr, _, _ = c.tool("cua_act", {"surface": tab3, "actions": [
                    {"op": "fill", "name": "Invoice Number", "text": inv_id},
                    {"op": "fill", "name": "Total Amount", "text": amt},
                    {"op": "click", "name": "Post Invoice"},
                ]})
                ok3 = "POSTED:INV-2026-8842|2450" in wr
                if not ok3:
                    detail3 = f"inv={inv_id!r} amt={amt!r} p_obs={p_obs[:240]} wr={wr[:160]}"
        finally:
            if prev_sid:
                c.tool("cua_close", {"surface": prev_sid, "close_app": True})
            if tab3:
                c.tool("cua_close", {"surface": tab3})
            steals3 = wd.stop()
        results.append({
            "hop": "3_preview_pdf_ocr_to_web",
            "ok": ok3 and len(steals3) == 0,
            "ms": round((time.perf_counter() - t0) * 1000.0, 1),
            "focus_steals": steals3,
            "detail": detail3,
        })

        # ── HOP 4: Hidden <input type="file" multiple> + Pure Dropzone Upload ──
        t0 = time.perf_counter()
        ok4, detail4 = False, ""
        tab4a, tab4b = "", ""
        try:
            f1 = os.path.join(tmp, "metrics.csv")
            f2 = os.path.join(tmp, "notes.md")
            open(f1, "w").write("p50,12ms\n")
            open(f2, "w").write("ship-it\n")

            o4a, _, _ = c.tool("cua_open", {"url": f"{base}/upload-hidden"})
            tab4a = extract_surface_id(o4a)
            r4a, _, _ = c.tool("cua_act", {"surface": tab4a, "actions": [
                {"op": "upload", "paths": [f1, f2]},
            ]})
            ok4a = "MULTI_OK:2|metrics.csv:p50,12ms;notes.md:ship-it" in r4a

            o4b, _, _ = c.tool("cua_open", {"url": f"{base}/upload-dropzone"})
            tab4b = extract_surface_id(o4b)
            # Find @eN ref of the drop target (contenteditable div, zero <input type=file>)
            mdz = re.search(r"@(e\d+)\s+textbox\s+\"Drop Target\"", o4b)
            dz_ref = mdz.group(1) if mdz else ""
            up_act = {"op": "upload", "paths": [f1]}
            if dz_ref:
                up_act["ref"] = dz_ref
            r4b, _, _ = c.tool("cua_act", {"surface": tab4b, "actions": [up_act]})
            ok4b = ("DROP_OK:metrics.csv|p50,12ms" in r4b) or ("PASTE_OK:metrics.csv|p50,12ms" in r4b)
            ok4 = ok4a and ok4b
            if not ok4:
                detail4 = f"hidden_ok={ok4a} ({r4a[:140]}) | drop_ok={ok4b} ({r4b[:140]})"
        finally:
            if tab4a:
                c.tool("cua_close", {"surface": tab4a})
            if tab4b:
                c.tool("cua_close", {"surface": tab4b})
        results.append({
            "hop": "4_web_hidden_and_dropzone_uploads",
            "ok": ok4,
            "ms": round((time.perf_counter() - t0) * 1000.0, 1),
            "focus_steals": [],
            "detail": detail4,
        })

        # ── HOP 5: Web Source -> Background Cocoa App + NSMenu Export -> Web Dest ──
        t0 = time.perf_counter()
        wd = FocusWatchdog(["DiriMultihopPad", "pad_app"])
        wd.start()
        ok5, detail5 = False, ""
        tab5a, tab5b, fx = "", "", None
        try:
            src_p = os.path.join(tmp, "pad_app.m")
            bin_p = os.path.join(tmp, "pad_app")
            export_p = os.path.join(tmp, "exported.json")
            open(src_p, "w").write(COCOA_PAD_SRC)
            subprocess.check_call(["clang", "-fobjc-arc", src_p, "-framework", "Cocoa", "-o", bin_p])
            fx = subprocess.Popen([bin_p, export_p], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            ready = fx.stdout.readline().strip()
            wid = ready.split("wid=")[1]
            pad_sid = f"win:{wid}"

            o5a, _, _ = c.tool("cua_open", {"url": f"{base}/relay-source"})
            tab5a = extract_surface_id(o5a)
            mp = re.search(r"(RELAY-\d+-SYNC)", o5a)
            payload = mp.group(1) if mp else ""

            pad_obs, _, _ = c.tool("cua_observe", {"surface": pad_sid, "mode": "tree"})
            mref = re.search(r"@(\d+)\s+input\b", pad_obs)
            fill_act = {"op": "fill", "ref": mref.group(1), "text": payload} if mref else {"op": "type", "text": payload}
            r_pad, _, _ = c.tool("cua_act", {"surface": pad_sid, "actions": [
                fill_act,
                {"op": "menu", "path": "File > Export Report"},
            ]})
            time.sleep(0.20)
            if not os.path.exists(export_p):
                detail5 = f"export file missing; r_pad={r_pad[:180]} pad_obs={pad_obs[:160]}"
            else:
                o5b, _, _ = c.tool("cua_open", {"url": f"{base}/relay-dest"})
                tab5b = extract_surface_id(o5b)
                r5b, _, _ = c.tool("cua_act", {"surface": tab5b, "actions": [
                    {"op": "upload", "paths": [export_p]},
                ]})
                ok5 = "MULTIHOP_COMPLETE:RELAY-9920-SYNC" in r5b
                if not ok5:
                    detail5 = f"r5b={r5b[:180]} file={open(export_p).read()[:120]}"
        finally:
            if tab5a:
                c.tool("cua_close", {"surface": tab5a})
            if tab5b:
                c.tool("cua_close", {"surface": tab5b})
            if fx:
                fx.terminate()
                try:
                    fx.wait(timeout=3)
                except Exception:
                    fx.kill()
            steals5 = wd.stop()
        results.append({
            "hop": "5_web_cocoa_menu_export_web_upload",
            "ok": ok5 and len(steals5) == 0,
            "ms": round((time.perf_counter() - t0) * 1000.0, 1),
            "focus_steals": steals5,
            "detail": detail5,
        })

    finally:
        c.close()
        srv.shutdown()
        shutil.rmtree(tmp, ignore_errors=True)

    return {
        "suite": "OSWorld Cross-App Multi-Hop",
        "passed": sum(1 for r in results if r["ok"]),
        "total": len(results),
        "total_focus_steals": sum(len(r["focus_steals"]) for r in results),
        "results": results,
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default=DEFAULT_BIN)
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()
    rep = run_benchmark(args.bin)
    if args.json:
        print(json.dumps(rep, indent=2))
    else:
        print(f"\n=== OSWORLD CROSS-APP MULTI-HOP ({rep['passed']}/{rep['total']}, focus_steals={rep['total_focus_steals']}) ===")
        for r in rep["results"]:
            st = "PASS" if r["ok"] else "FAIL"
            fs = f" STEALS={r['focus_steals']}" if r["focus_steals"] else ""
            print(f"  [{st}] {r['hop']:36s} {r['ms']:7.1f} ms{fs}  {r['detail']}")


if __name__ == "__main__":
    main()
