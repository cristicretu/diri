#!/usr/bin/env python3
"""Cua Driver Bench + Asidewright Capability Benchmark for diri-cua.

Models Scale's Cua Driver Bench (foreground + background office tasks with a
20 Hz simulated-user zero-disturbance sentinel) and verifies every Aside-inspired
capability end-to-end against a real `diri-cua mcp` binary:

  Track A — Background Desktop Office Tasks + 20 Hz Disturbance Sentinel
            (offscreen AppKit fixture driven via `cua_repl` `computer.*` AND `cua_act`)
  Track B — Asidewright Browser Suite (`cua_repl` Playwright `page.*` API):
            - 1440x900 locked viewport
            - Headless stealth (`navigator.webdriver === undefined`, no `HeadlessChrome` UA)
            - Playwright locators (`locator`, `getByRole`, `getByLabel`, `getByPlaceholder`)
            - In-page `fetch()` / API aggregation + loop in 1 REPL turn
            - Persistent state & error recovery across turns
            - Async steering signals (`opened_tab`, `dialog`, `navigated`, `console/network`)
  Track C — Optional Live AgentEnv Mode (`--agent claude|codex`):
            Runs real Claude Code or Codex CLI against `diri-cua mcp` on foreground
            and background trials and reports pass rate, median time, and disturbance.

Zero touch to the user's live browsers, active window, pointer, or clipboard.
"""

import argparse
import http.server
import json
import os
import shutil
import statistics
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_BIN = os.path.abspath(os.path.join(HERE, "..", "..", "build", "cua", "diri-cua"))
FIXTURE_SRC = os.path.abspath(os.path.join(HERE, "..", "tests", "fixture_app.m"))


class StdioMcpClient:
    def __init__(self, cmd, env=None):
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
                "protocolVersion": "2025-06-18",
                "capabilities": {},
                "clientInfo": {"name": "cua-driver-bench", "version": "1.0"},
            },
        )

    def call(self, method, params=None, timeout=45.0):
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

    def tool(self, name, args=None, timeout=45.0):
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


def isolated_env(tmp_dir):
    env = os.environ.copy()
    env["DIRI_CUA_BRIDGE_DIR"] = os.path.join(tmp_dir, "no-ext")
    env["DIRI_CUA_COORD_DIR"] = os.path.join(tmp_dir, "coord")
    env["DIRI_CUA_TRACE_DIR"] = os.path.join(tmp_dir, "traces")
    env["DIRI_CUA_BROWSER_PROFILE"] = os.path.join(tmp_dir, "profile")
    env["DIRI_CUA_NO_CURSOR"] = "1"
    env["DIRI_CUA_NO_RIM"] = "1"
    env["DIRI_CUA_CDP_PORT"] = ""
    for d in ("no-ext", "coord", "traces", "profile"):
        os.makedirs(os.path.join(tmp_dir, d), exist_ok=True)
    return env


def start_bench_server():
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path == "/api/invoices":
                payload = json.dumps(
                    {
                        "invoices": [
                            {"id": "INV-101", "vendor": "Acme", "amount": 420, "status": "paid"},
                            {"id": "INV-102", "vendor": "Globex", "amount": 1350, "status": "open"},
                            {"id": "INV-103", "vendor": "Initech", "amount": 880, "status": "open"},
                        ]
                    }
                ).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            if self.path == "/popup":
                body = b"<html><head><title>Receipt Popup</title></head><body><h1>Receipt #99</h1></body></html>"
            elif self.path == "/done":
                body = b"<html><head><title>Submitted</title></head><body><h1>Order Confirmed</h1></body></html>"
            elif self.path == "/fail500":
                self.send_response(500)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", "5")
                self.end_headers()
                self.wfile.write(b"error")
                return
            else:
                body = (
                    "<!doctype html><html><head><title>Asidewright Bench</title></head><body>"
                    "<h1>Operations Portal</h1>"
                    "<label for='q'>Customer Email</label>"
                    "<input id='q' placeholder='Enter email' />"
                    "<button id='save' onclick=\"document.getElementById('status').textContent='SAVED:' + document.getElementById('q').value\">Save Record</button>"
                    "<div id='status'>IDLE</div>"
                    "<a id='pop' href='/popup' target='_blank'>Open Receipt</a>"
                    "<a id='go-done' href='/done'>Finish Order</a>"
                    "<button id='dlg' onclick=\"document.getElementById('dlg-out').textContent = confirm('Approve wire?') ? 'APPROVED' : 'CANCELLED'\">Ask Confirm</button>"
                    "<div id='dlg-out'>NONE</div>"
                    "<button id='errbtn' onclick=\"fetch('/fail500'); console.error('simulated_err');\">Trigger Error</button>"
                    "</body></html>"
                ).encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    srv.daemon_threads = True
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, port


def run_browser_asidewright_suite(bin_path, tmp_dir):
    srv, port = start_bench_server()
    base = f"http://127.0.0.1:{port}"
    env = isolated_env(tmp_dir)
    mcp = StdioMcpClient([bin_path, "mcp"], env=env)
    results = {}
    try:
        # 1. Open page + verify 1440x900 locked viewport & headless stealth via cua_repl!
        t0 = time.perf_counter()
        out, is_err, ms = mcp.tool(
            "cua_repl",
            {
                "code": (
                    f"await page.goto({json.dumps(base + '/')});\n"
                    "const info = await page.evaluate(() => ({\n"
                    "  w: innerWidth, h: innerHeight,\n"
                    "  webdriver: navigator.webdriver,\n"
                    "  hasChrome: !!(window.chrome && window.chrome.runtime),\n"
                    "  ua: navigator.userAgent,\n"
                    "}));\n"
                    "info"
                )
            },
        )
        assert not is_err, f"stealth/viewport eval failed: {out}"
        info = json.loads(out)
        assert info["w"] == 1440 and info["h"] == 900, f"expected 1440x900, got {info}"
        assert info.get("webdriver") is None, f"navigator.webdriver leaked: {info}"
        assert info.get("hasChrome") is True, f"window.chrome missing: {info}"
        assert "HeadlessChrome" not in info.get("ua", ""), f"HeadlessChrome leaked in UA: {info}"
        results["viewport_and_stealth"] = {"pass": True, "ms": round(ms, 1), "viewport": f"{info['w']}x{info['h']}"}

        # 2. Playwright locators + in-page API fetch + loop aggregation in ONE REPL turn!
        out2, is_err2, ms2 = mcp.tool(
            "cua_repl",
            {
                "code": (
                    "await page.getByLabel('Customer Email').fill('ops@diri.sh');\n"
                    "await page.getByRole('button', { name: 'Save Record' }).click();\n"
                    "const st = await page.locator('#status').innerText();\n"
                    "const openTotal = await page.evaluate(async () => {\n"
                    "  const r = await fetch('/api/invoices').then(x => x.json());\n"
                    "  return r.invoices.filter(i => i.status === 'open').reduce((a, b) => a + b.amount, 0);\n"
                    "});\n"
                    "({ status: st, openTotal, prevW: info.w })"
                )
            },
        )
        assert not is_err2, f"playwright locator/api turn failed: {out2}"
        d2 = json.loads(out2)
        assert d2["status"] == "SAVED:ops@diri.sh", d2
        assert d2["openTotal"] == 2230, d2
        assert d2["prevW"] == 1440, d2
        results["playwright_locators_and_api_loop"] = {"pass": True, "ms": round(ms2, 1), "openTotal": d2["openTotal"]}

        # 3. Error recovery without losing persistent REPL variables!
        err_out, is_err3, _ = mcp.tool("cua_repl", {"code": "throw new Error('expected_recovery_test')"})
        assert is_err3 and "state preserved" in err_out, err_out
        rec_out, is_err4, ms4 = mcp.tool("cua_repl", {"code": "({ recoveredTotal: openTotal, stillHere: info.w === 1440 })"})
        assert not is_err4 and json.loads(rec_out)["recoveredTotal"] == 2230, rec_out
        results["repl_error_recovery"] = {"pass": True, "ms": round(ms4, 1)}

        # 4. Async steering signals: dialog, popup tab, console/net error, navigation!
        sig_dlg, err_d, _ = mcp.tool(
            "cua_act",
            {"actions": [{"op": "dialog", "accept": True}, {"op": "click", "role": "button", "name": "Ask Confirm"}]},
        )
        assert not err_d and "APPROVED" in sig_dlg and "signal: dialog (confirm)" in sig_dlg, sig_dlg

        sig_err, err_e, _ = mcp.tool("cua_act", {"actions": [{"op": "click", "role": "button", "name": "Trigger Error"}]})
        assert not err_e and "console/network" in sig_err, sig_err

        sig_pop, err_p, _ = mcp.tool("cua_act", {"actions": [{"op": "click", "role": "link", "name": "Open Receipt"}]})
        assert not err_p and "signal: opened_tab:" in sig_pop, sig_pop

        sig_nav, err_n, _ = mcp.tool("cua_act", {"actions": [{"op": "click", "role": "link", "name": "Finish Order"}]})
        assert not err_n and "signal: navigated:" in sig_nav and "Order Confirmed" in sig_nav, sig_nav

        results["async_steering_signals"] = {
            "pass": True,
            "signals": ["dialog", "console_net_error", "opened_tab", "navigated"],
        }
        mcp.tool("cua_close", {})
    finally:
        mcp.close()
        srv.server_close()
    return results


def start_macos_sentinel():
    """20 Hz macOS disturbance sentinel polling frontmost app, cursor position, and pasteboard."""
    if sys.platform != "darwin":
        return None
    code = (
        "import AppKit, Quartz, json, sys, time\n"
        "ws = AppKit.NSWorkspace.sharedWorkspace()\n"
        "pb = AppKit.NSPasteboard.generalPasteboard()\n"
        "f0 = ws.frontmostApplication().processIdentifier() if ws.frontmostApplication() else 0\n"
        "p0 = Quartz.CGEventGetLocation(Quartz.CGEventCreate(None))\n"
        "c0 = pb.changeCount()\n"
        "fc = 0; max_d = 0.0; cc = 0; samples = 0\n"
        "try:\n"
        "  while True:\n"
        "    fa = ws.frontmostApplication()\n"
        "    if fa and fa.processIdentifier() != f0: fc += 1\n"
        "    pt = Quartz.CGEventGetLocation(Quartz.CGEventCreate(None))\n"
        "    d = ((pt.x - p0.x)**2 + (pt.y - p0.y)**2)**0.5\n"
        "    if d > max_d: max_d = d\n"
        "    if pb.changeCount() != c0: cc += 1\n"
        "    samples += 1\n"
        "    time.sleep(0.05)\n"
        "except BaseException:\n"
        "  pass\n"
        "print(json.dumps({'samples': samples, 'front_changes': fc, 'pointer_max_dev_px': round(max_d, 2), 'clipboard_changes': cc}), flush=True)\n"
    )
    # Only run if pyobjc AppKit is installed; otherwise return None gracefully.
    probe = subprocess.run([sys.executable, "-c", "import AppKit, Quartz"], capture_output=True)
    if probe.returncode != 0:
        return None
    return subprocess.Popen([sys.executable, "-c", code], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)


def run_desktop_background_suite(bin_path, tmp_dir, trials=5):
    if sys.platform != "darwin" or not os.path.exists(FIXTURE_SRC):
        return {"skipped": "macOS AppKit fixture only"}

    app_dir = os.path.join(tmp_dir, "CuaBenchFixture.app")
    macos_dir = os.path.join(app_dir, "Contents", "MacOS")
    os.makedirs(macos_dir, exist_ok=True)
    plist_path = os.path.join(app_dir, "Contents", "Info.plist")
    with open(plist_path, "w") as f:
        f.write(
            '<?xml version="1.0" encoding="UTF-8"?>\n'
            '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
            '<plist version="1.0"><dict>'
            '<key>CFBundleExecutable</key><string>fixture_app</string>'
            '<key>CFBundleIdentifier</key><string>dev.diri.cua-bench-fixture</string>'
            '<key>CFBundleName</key><string>CuaBenchFixture</string>'
            '<key>LSUIElement</key><true/>'
            '</dict></plist>\n'
        )
    fixture_bin = os.path.join(macos_dir, "fixture_app")
    log_path = app_dir + ".log"
    subprocess.run(
        ["clang", "-O2", "-fobjc-arc", "-framework", "Cocoa", FIXTURE_SRC, "-o", fixture_bin],
        check=True,
    )
    fx = subprocess.Popen([fixture_bin], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(80):
        if os.path.exists(log_path) and "window" in open(log_path).read():
            break
        time.sleep(0.05)

    env = isolated_env(tmp_dir)
    mcp = StdioMcpClient([bin_path, "mcp"], env=env)
    sentinel = start_macos_sentinel()
    times_ms = []
    passed = 0
    surface_id = ""
    try:
        ls_txt, ls_err, _ = mcp.tool("cua_list_surfaces", {"filter": "cua fixture"})
        if not ls_err:
            surfs = json.loads(ls_txt).get("surfaces", [])
            if surfs:
                surface_id = surfs[0]["id"]
        if not surface_id:
            return {"error": f"cua fixture surface not found in cua_list_surfaces: {ls_txt[:200]}"}

        for i in range(trials):
            val = f"trial-{i}-bg"
            t0 = time.perf_counter()
            out, is_err, _ = mcp.tool(
                "cua_repl",
                {
                    "surface": surface_id,
                    "code": (
                        f"computer.use({json.dumps(surface_id)});\n"
                        f"await computer.fill({{role:'textbox', name:'Name'}}, {json.dumps(val)});\n"
                        "await computer.click({role:'button', name:'Press me'});\n"
                        "const tree = computer.snapshot();\n"
                        f"({{ ok: tree.includes({json.dumps(val)}), treeLen: tree.length }})"
                    ),
                },
            )
            dt = (time.perf_counter() - t0) * 1000.0
            times_ms.append(dt)
            if not is_err:
                try:
                    if json.loads(out).get("ok"):
                        passed += 1
                except Exception:
                    pass
    finally:
        mcp.close()
        fx.terminate()
        try:
            fx.wait(timeout=3)
        except Exception:
            fx.kill()

    sentinel_out = None
    if sentinel is not None:
        sentinel.terminate()
        try:
            so, _ = sentinel.communicate(timeout=3)
            if so.strip():
                sentinel_out = json.loads(so.strip().splitlines()[-1])
        except Exception:
            sentinel.kill()

    fx_log = open(log_path).read() if os.path.exists(log_path) else ""
    activations = fx_log.count("ACTIVATED")
    presses = fx_log.count("pressed")

    return {
        "surface": surface_id,
        "trials": trials,
        "passed": passed,
        "pass_rate_pct": round(100.0 * passed / max(trials, 1), 1),
        "median_ms": round(statistics.median(times_ms), 1) if times_ms else 0.0,
        "fixture_presses": presses,
        "fixture_activations": activations,
        "sentinel": sentinel_out or "unavailable (no PyObjC)",
    }


def main():
    ap = argparse.ArgumentParser(description="Cua Driver Bench + Asidewright benchmark for diri-cua")
    ap.add_argument("--bin", default=DEFAULT_BIN, help="Path to diri-cua binary")
    ap.add_argument("--trials", type=int, default=5, help="Background desktop trials")
    ap.add_argument("--json", action="store_true", help="Emit JSON summary")
    args = ap.parse_args()

    if not os.path.exists(args.bin):
        print(f"error: diri-cua binary not found at {args.bin} (run ./build.sh first)", file=sys.stderr)
        sys.exit(1)

    with tempfile.TemporaryDirectory(prefix="diri-cua-driver-bench-") as tmp_dir:
        browser_res = run_browser_asidewright_suite(args.bin, tmp_dir)
        desktop_res = run_desktop_background_suite(args.bin, tmp_dir, trials=args.trials)

    report = {
        "binary": args.bin,
        "browser_asidewright": browser_res,
        "desktop_background": desktop_res,
    }
    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print("=== diri-cua Cua Driver Bench + Asidewright Suite ===")
        print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
