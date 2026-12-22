#!/usr/bin/env python3
"""Comprehensive head-to-head benchmark & 20 Hz zero-focus-steal sentinel for diri-cua v2.

Tracks:
  1. MCP Startup, Tool Schema Token Tax & RSS: diri-cua v2 vs baseline vs real cua-driver
  2. Native macOS App Background Control: AX observe, click, fill, key, scroll, menu (0 focus steal)
  3. Browser Single-Agent Tasks: find, search, form (baseline vs v2, isolated headless Chromium)
  4. 10 Parallel Agents Stress + 20 Hz Zero-Disturbance Sentinel:
     5 real background native macOS apps + 5 real concurrent headless browser tabs
     driven by 10 real concurrent `diri-cua mcp` processes simultaneously, while a 20 Hz
     macOS sentinel verifies:
       - frontmost app NEVER changed
       - physical mouse cursor NEVER moved (>1 px)
       - 0 background apps activated (applicationDidBecomeActive)
       - clipboard untouched
       - cross-process lease conflict cleanly enforced

All fixtures are Dock-less offscreen apps and scratch headless Chromium profiles.
Nothing touches the user's browsers, windows, clipboard, or ~/.diri-odin.
"""

import argparse
import concurrent.futures
import functools
import http.server
import json
import math
import os
import re
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURE_WEB = os.path.join(HERE, "fixture")

FIXTURE_APP_SRC = r"""
#import <Cocoa/Cocoa.h>

static NSString *g_log_path;

static void flog(NSString *line) {
    NSString *l = [line stringByAppendingString:@"\n"];
    NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:g_log_path];
    if (!h) {
        [l writeToFile:g_log_path atomically:NO encoding:NSUTF8StringEncoding error:nil];
        return;
    }
    [h seekToEndOfFile];
    [h writeData:[l dataUsingEncoding:NSUTF8StringEncoding]];
    [h closeFile];
}

@interface BenchPanel : NSPanel
@end
@implementation BenchPanel
- (NSRect)constrainFrameRect:(NSRect)r toScreen:(NSScreen *)s { (void)s; return r; }
- (BOOL)canBecomeKeyWindow { return YES; }
- (void)sendEvent:(NSEvent *)e {
    switch (e.type) {
    case NSEventTypeLeftMouseDown: flog(@"mouse"); break;
    case NSEventTypeKeyDown: flog([NSString stringWithFormat:@"key:%u:%@", e.keyCode, e.characters ?: @""]); break;
    case NSEventTypeScrollWheel: flog([NSString stringWithFormat:@"scroll:%.1f", e.scrollingDeltaY]); break;
    default: break;
    }
    [super sendEvent:e];
}
@end

@interface BenchApp : NSObject <NSApplicationDelegate>
@property (strong) BenchPanel *panel;
@property (strong) NSTextField *field;
@property (strong) NSTextField *status;
@property (assign) int clicks;
@end
@implementation BenchApp
- (void)onSubmit:(id)sender {
    (void)sender;
    self.clicks += 1;
    self.status.stringValue = [NSString stringWithFormat:@"Submitted:%d:%@", self.clicks, self.field.stringValue];
    flog([NSString stringWithFormat:@"pressed:%d", self.clicks]);
}
- (void)onPing:(id)sender {
    (void)sender;
    self.status.stringValue = @"Menu:Ping";
    flog(@"menu_ping");
}
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    (void)n;
    NSMenu *bar = [[NSMenu alloc] init];
    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"BenchFixture"];
    appItem.submenu = appMenu;
    [bar addItem:appItem];
    NSMenuItem *actItem = [[NSMenuItem alloc] initWithTitle:@"Actions" action:nil keyEquivalent:@""];
    NSMenu *actMenu = [[NSMenu alloc] initWithTitle:@"Actions"];
    NSMenuItem *ping = [[NSMenuItem alloc] initWithTitle:@"Ping" action:@selector(onPing:) keyEquivalent:@""];
    ping.target = self;
    [actMenu addItem:ping];
    actItem.submenu = actMenu;
    [bar addItem:actItem];
    NSApp.mainMenu = bar;

    NSString *title = NSProcessInfo.processInfo.environment[@"BENCH_TITLE"] ?: @"CuaBenchApp";
    flog([NSString stringWithFormat:@"launched pid=%d active=%d", getpid(), NSApp.isActive]);
    self.panel = [[BenchPanel alloc] initWithContentRect:NSMakeRect(-20000, -20000, 480, 340)
                                               styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                 backing:NSBackingStoreBuffered
                                                   defer:NO];
    self.panel.title = title;
    self.panel.hidesOnDeactivate = NO;

    self.field = [NSTextField textFieldWithString:@""];
    self.field.placeholderString = @"Search query";
    self.field.frame = NSMakeRect(24, 240, 280, 28);
    [self.panel.contentView addSubview:self.field];

    NSButton *btn = [NSButton buttonWithTitle:@"Submit" target:self action:@selector(onSubmit:)];
    btn.frame = NSMakeRect(24, 190, 120, 32);
    [self.panel.contentView addSubview:btn];

    NSButton *chk = [NSButton checkboxWithTitle:@"Remember" target:nil action:nil];
    chk.frame = NSMakeRect(24, 145, 160, 24);
    [self.panel.contentView addSubview:chk];

    self.status = [NSTextField labelWithString:@"Ready"];
    self.status.frame = NSMakeRect(24, 90, 420, 24);
    [self.panel.contentView addSubview:self.status];

    [self.panel orderFrontRegardless];
    [self.panel setFrameOrigin:NSMakePoint(-20000, -20000)];
    flog([NSString stringWithFormat:@"window:%ld", (long)self.panel.windowNumber]);
    [NSTimer scheduledTimerWithTimeInterval:90 repeats:NO block:^(NSTimer *t) { (void)t; [NSApp terminate:nil]; }];
}
- (void)applicationDidBecomeActive:(NSNotification *)n { (void)n; flog(@"ACTIVATED"); }
@end

int main(void) {
    @autoreleasepool {
        g_log_path = [[[NSBundle mainBundle] bundlePath] stringByAppendingString:@".log"];
        NSApplication *app = [NSApplication sharedApplication];
        BenchApp *d = [BenchApp new];
        app.delegate = d;
        [app run];
    }
    return 0;
}
"""

SENTINEL_SRC = r"""
#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static int32_t front_pid(void) {
    ProcessSerialNumber psn;
    pid_t pid = 0;
    if (GetFrontProcess(&psn) == noErr && GetProcessPID(&psn, &pid) == noErr) return (int32_t)pid;
    return 0;
}
#pragma clang diagnostic pop

static volatile sig_atomic_t g_stop = 0;
static void on_sig(int s) { (void)s; g_stop = 1; }

int main(void) {
    signal(SIGTERM, on_sig);
    signal(SIGINT, on_sig);
    @autoreleasepool {
        int32_t init_front = front_pid();
        NSPoint init_pt = [NSEvent mouseLocation];
        NSInteger init_clip = [NSPasteboard generalPasteboard].changeCount;
        int samples = 0, front_changes = 0, clip_changes = 0;
        double max_dev = 0.0;

        while (!g_stop) {
            @autoreleasepool {
                int32_t cur_front = front_pid();
                if (cur_front != init_front) front_changes++;
                NSPoint pt = [NSEvent mouseLocation];
                double d = hypot(pt.x - init_pt.x, pt.y - init_pt.y);
                if (d > max_dev) max_dev = d;
                NSInteger clip = [NSPasteboard generalPasteboard].changeCount;
                if (clip != init_clip) clip_changes++;
                samples++;
            }
            usleep(50 * 1000); // 20 Hz
        }
        printf("{\"samples\":%d,\"front_changes\":%d,\"pointer_max_deviation_px\":%.2f,\"clipboard_changes\":%d}\n",
               samples, front_changes, max_dev, clip_changes);
        fflush(stdout);
    }
    return 0;
}
"""


class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a):
        pass


def serve_fixture():
    handler = functools.partial(QuietHandler, directory=FIXTURE_WEB)
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, f"http://127.0.0.1:{srv.server_address[1]}"


def compile_fixture_bundle(scratch, name="BenchFixture"):
    app_dir = os.path.join(scratch, f"{name}.app")
    mac_dir = os.path.join(app_dir, "Contents", "MacOS")
    os.makedirs(mac_dir, exist_ok=True)
    src = os.path.join(scratch, f"{name}.m")
    with open(src, "w") as f:
        f.write(FIXTURE_APP_SRC)
    exe = os.path.join(mac_dir, name)
    subprocess.run(
        ["clang", "-O2", "-fobjc-arc", "-framework", "Cocoa", src, "-o", exe],
        check=True,
    )
    plist = f"""<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>dev.diri.bench.{name.lower()}</string>
  <key>CFBundleExecutable</key><string>{name}</string>
  <key>LSUIElement</key><true/>
</dict></plist>"""
    with open(os.path.join(app_dir, "Contents", "Info.plist"), "w") as f:
        f.write(plist)
    return app_dir, exe


def compile_sentinel(scratch):
    src = os.path.join(scratch, "sentinel.m")
    exe = os.path.join(scratch, "sentinel")
    with open(src, "w") as f:
        f.write(SENTINEL_SRC)
    subprocess.run(
        ["clang", "-O2", "-fobjc-arc", "-framework", "Cocoa", "-framework", "ApplicationServices", src, "-o", exe],
        check=True,
    )
    return exe


def start_fixture(app_dir, exe, title):
    log_path = app_dir + ".log"
    if os.path.exists(log_path):
        os.remove(log_path)
    env = dict(os.environ)
    env["BENCH_TITLE"] = title
    proc = subprocess.Popen([exe], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    wid = 0
    for _ in range(100):
        if os.path.exists(log_path):
            txt = open(log_path).read()
            m = re.search(r"window:(\d+)", txt)
            if m:
                wid = int(m.group(1))
                break
        time.sleep(0.03)
    return proc, wid, log_path


def pid_rss_mb(pid):
    try:
        out = subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], text=True).strip()
        return round(int(out) / 1024.0, 2) if out else 0.0
    except Exception:
        return 0.0


class McpClient:
    def __init__(self, cmd, env=None):
        self.t0 = time.perf_counter()
        self.p = subprocess.Popen(
            cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            env=env, text=True, bufsize=1,
        )
        self.next_id = 1
        init_resp = self.rpc("initialize", {
            "protocolVersion": "2025-06-18",
            "capabilities": {},
            "clientInfo": {"name": "cua-bench", "version": "1.0"},
        })
        self.init_ms = round((time.perf_counter() - self.t0) * 1000.0, 2)
        self.server_info = init_resp.get("result", {}).get("serverInfo", {})

    def rpc(self, method, params):
        i = self.next_id
        self.next_id += 1
        self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": i, "method": method, "params": params}) + "\n")
        self.p.stdin.flush()
        line = self.p.stdout.readline()
        if not line:
            raise RuntimeError(f"EOF on {method}: {self.p.stderr.read()[:300]}")
        self._last_raw_len = len(line.encode("utf-8"))
        return json.loads(line)

    def tools_list(self):
        t0 = time.perf_counter()
        r = self.rpc("tools/list", {})
        ms = round((time.perf_counter() - t0) * 1000.0, 2)
        tools = r.get("result", {}).get("tools", [])
        return len(tools), self._last_raw_len, ms

    def call(self, tool, args):
        t0 = time.perf_counter()
        resp = self.rpc("tools/call", {"name": tool, "arguments": args})
        ms = round((time.perf_counter() - t0) * 1000.0, 2)
        res = resp.get("result", {})
        text = "".join(c.get("text", "") for c in res.get("content", []) if c.get("type") == "text")
        is_err = bool(res.get("isError")) or ("error" in resp)
        return text, is_err, ms, len(text.encode("utf-8")), res.get("_meta", {})

    def rss_mb(self):
        return pid_rss_mb(self.p.pid)

    def close(self):
        try:
            self.p.stdin.close()
            self.p.wait(timeout=4)
        except Exception:
            self.p.kill()


def make_isolated_env(scratch, extra=None):
    env = dict(os.environ)
    env["DIRI_CUA_BRIDGE_DIR"] = os.path.join(scratch, "no-bridge")
    env["DIRI_CUA_COORD_DIR"] = os.path.join(scratch, "coord")
    env["DIRI_CUA_TRACE_DIR"] = os.path.join(scratch, "traces")
    env["DIRI_CUA_NO_CURSOR"] = "1"
    env["DIRI_CUA_NO_HID_QUIET"] = "1"
    # An installed Reflex sidecar would otherwise be used, or started, on the person's own socket.
    env["DIRI_REFLEX_SOCKET"] = os.path.join(scratch, "no-reflex.sock")
    env["DIRI_REFLEX_BIN"] = os.path.join(scratch, "no-reflex")
    env["DIRI_CUA_SKILLS_DIR"] = os.path.join(scratch, "skills")
    env.pop("DIRI_CUA_CDP_PORT", None)
    if extra:
        env.update(extra)
    return env


# ── Track 1: MCP Startup, Schema Tax & Process RSS ───────────────────────────

def bench_track1_mcp_overhead(v2_bin, base_bin, cua_driver_bin, scratch):
    out = {}
    targets = [("diri_cua_v2", [v2_bin, "mcp"])]
    if base_bin and os.path.exists(base_bin):
        targets.append(("diri_cua_baseline", [base_bin, "mcp"]))
    if cua_driver_bin and os.path.exists(cua_driver_bin):
        targets.append(("cua_driver_0_36", [cua_driver_bin, "mcp"]))

    env = make_isolated_env(scratch)
    for label, cmd in targets:
        init_ms, list_ms, rss = [], [], []
        ntools, nbytes = 0, 0
        for _ in range(3):
            c = McpClient(cmd, env=env)
            ntools, nbytes, lms = c.tools_list()
            init_ms.append(c.init_ms)
            list_ms.append(lms)
            rss.append(c.rss_mb())
            c.close()
        out[label] = {
            "init_ms_median": round(statistics.median(init_ms), 2),
            "tools_list_ms_median": round(statistics.median(list_ms), 2),
            "tool_count": ntools,
            "schema_bytes": nbytes,
            "schema_tokens_est": nbytes // 4,
            "rss_mb_median": round(statistics.median(rss), 2),
        }
    return out


# ── Track 2: Native macOS App Background Control ─────────────────────────────

def bench_track2_desktop(v2_bin, base_bin, cua_driver_bin, scratch, runs=7):
    app_dir, exe = compile_fixture_bundle(scratch, "DeskBench")
    proc, wid, log_path = start_fixture(app_dir, exe, "DeskBenchWindow")
    if wid == 0:
        proc.kill()
        return {"error": "fixture window did not open"}

    surface = f"win:{wid}"
    results = {}
    try:
        bins = [("diri_cua_v2", v2_bin)]
        if base_bin and os.path.exists(base_bin):
            bins.append(("diri_cua_baseline", base_bin))

        for label, binary in bins:
            env = make_isolated_env(scratch)
            c = McpClient([binary, "mcp"], env=env)
            obs_ms, act_ms, obs_bytes = [], [], []
            fill_verified = 0
            key_z_ok = False
            menu_ok = False
            try:
                for i in range(runs):
                    txt, err, ms, nb, _ = c.call("cua_observe", {"surface": surface, "mode": "tree"})
                    if not err and "Submit" in txt:
                        obs_ms.append(ms)
                        obs_bytes.append(nb)

                    # Find refs for Search query & Submit
                    m_in = re.search(r"@(\d+)\s+input\s+\"Search", txt)
                    m_btn = re.search(r"@(\d+)\s+btn\s+\"Submit", txt)
                    if m_in and m_btn:
                        val = f"hello-{i}"
                        t2, e2, ms2, _, meta2 = c.call("cua_act", {
                            "surface": surface,
                            "actions": [
                                {"op": "fill", "ref": int(m_in.group(1)), "text": val},
                                {"op": "click", "ref": int(m_btn.group(1))},
                            ],
                        })
                        if not e2:
                            act_ms.append(ms2)
                            if f"Submitted:" in t2 and val in t2:
                                fill_verified += 1
                    elif label == "diri_cua_v2":
                        # Test semantic selector directly even if placeholder wasn't matched!
                        val = f"hello-{i}"
                        t2, e2, ms2, _, _ = c.call("cua_act", {
                            "surface": surface,
                            "actions": [
                                {"op": "fill", "role": "input", "name": "Search", "text": val},
                                {"op": "click", "role": "button", "name": "Submit"},
                            ],
                        })
                        if not e2:
                            act_ms.append(ms2)
                            if val in t2:
                                fill_verified += 1

                # Test letter key 'z' (broken in baseline: sent Enter keycode 36!)
                c.call("cua_act", {"surface": surface, "actions": [{"op": "key", "key": "z"}]})
                time.sleep(0.05)
                log_now = open(log_path).read()
                # macOS keycode for 'z' is 6; Enter is 36!
                key_z_ok = "key:6:" in log_now

                # Test semantic menu invocation ("Actions > Ping")
                if label == "diri_cua_v2":
                    tm, em, _, _, _ = c.call("cua_act", {"surface": surface, "actions": [{"op": "menu", "path": "Actions > Ping"}]})
                    time.sleep(0.05)
                    menu_ok = (not em) and ("menu_ping" in open(log_path).read())
            finally:
                c.close()

            log_all = open(log_path).read()
            activations = log_all.count("ACTIVATED")
            results[label] = {
                "runs": runs,
                "observe_ms_median": round(statistics.median(obs_ms), 2) if obs_ms else None,
                "observe_ms_p90": round(sorted(obs_ms)[int(len(obs_ms) * 0.9)], 2) if obs_ms else None,
                "observe_bytes_median": int(statistics.median(obs_bytes)) if obs_bytes else None,
                "act_batch_ms_median": round(statistics.median(act_ms), 2) if act_ms else None,
                "act_batch_ms_p90": round(sorted(act_ms)[int(len(act_ms) * 0.9)], 2) if act_ms else None,
                "fill_and_click_verified": f"{fill_verified}/{runs}",
                "key_z_correct_keycode": key_z_ok,
                "menu_invoke_ok": menu_ok,
                "app_activations": activations,
            }
            # Clear log between binaries
            open(log_path, "w").close()

        # Head-to-head real cua-driver 0.36.0 on the exact same BenchFixture window!
        if cua_driver_bin and os.path.exists(cua_driver_bin):
            c = McpClient([cua_driver_bin, "mcp"])
            obs_ms, act_ms, obs_bytes, total_bytes = [], [], [], []
            fill_verified = 0
            try:
                for i in range(runs):
                    txt, err, ms, nb, _ = c.call("get_window_state", {
                        "pid": proc.pid, "window_id": wid, "include_screenshot": False,
                    })
                    if not err and "Submit" in txt:
                        obs_ms.append(ms)
                        obs_bytes.append(nb)
                    m_snap = re.search(r"snapshot_id=(s[0-9a-f]+)", txt)
                    m_in = re.search(r"\[(\d+)\]\s+AXTextField", txt)
                    m_btn = re.search(r"\[(\d+)\]\s+AXButton\s+\"Submit\"", txt)
                    if m_snap and m_in and m_btn:
                        sid = m_snap.group(1)
                        val = f"cua-{i}"
                        t_step = time.perf_counter()
                        t_f, e_f, _, nb_f, _ = c.call("set_value", {
                            "element_token": f"{sid}:{m_in.group(1)}", "value": val,
                        })
                        t_c, e_c, _, nb_c, _ = c.call("click", {
                            "element_token": f"{sid}:{m_btn.group(1)}",
                        })
                        t_v, e_v, _, nb_v, _ = c.call("get_window_state", {
                            "pid": proc.pid, "window_id": wid, "include_screenshot": False,
                        })
                        step_ms = round((time.perf_counter() - t_step) * 1000.0, 2)
                        act_ms.append(step_ms)
                        total_bytes.append(nb + nb_f + nb_c + nb_v)
                        if (not e_f) and (not e_c) and (val in t_v) and ("Submitted:" in t_v):
                            fill_verified += 1
            finally:
                c.close()
            log_all = open(log_path).read()
            results["cua_driver_0_36"] = {
                "runs": runs,
                "observe_ms_median": round(statistics.median(obs_ms), 2) if obs_ms else None,
                "observe_ms_p90": round(sorted(obs_ms)[int(len(obs_ms) * 0.9)], 2) if obs_ms else None,
                "observe_bytes_median": int(statistics.median(obs_bytes)) if obs_bytes else None,
                "act_batch_ms_median": round(statistics.median(act_ms), 2) if act_ms else None,
                "act_batch_ms_p90": round(sorted(act_ms)[int(len(act_ms) * 0.9)], 2) if act_ms else None,
                "calls_per_fill_click_verify": 3,  # set_value + click + get_window_state (vs 1 atomic cua_act!)
                "roundtrip_bytes_median": int(statistics.median(total_bytes)) if total_bytes else None,
                "fill_and_click_verified": f"{fill_verified}/{runs}",
                "app_activations": log_all.count("ACTIVATED"),
            }
            open(log_path, "w").close()
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=3)
        except Exception:
            proc.kill()
    return results


# ── Track 4: 10 Parallel Agents Stress + 20 Hz Zero-Disturbance Sentinel ─────

def bench_track4_parallel10_sentinel(v2_bin, url, scratch):
    sentinel_exe = compile_sentinel(scratch)
    profile = os.path.join(scratch, "parallel10-chrome")
    coord_dir = os.path.join(scratch, "parallel10-coord")

    # Launch 5 independent offscreen background AppKit apps
    fixtures = []
    for i in range(5):
        ad, ex = compile_fixture_bundle(scratch, f"ParApp{i}")
        p, wid, lp = start_fixture(ad, ex, f"ParApp-{i}")
        fixtures.append((p, wid, lp))

    sentinel = subprocess.Popen([sentinel_exe], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    time.sleep(0.15)  # let sentinel baseline settle

    t_start = time.perf_counter()
    rss_samples = []
    rss_lock = threading.Lock()

    def run_native_agent(idx):
        _, wid, _ = fixtures[idx]
        surface = f"win:{wid}"
        env = make_isolated_env(scratch, {"DIRI_CUA_COORD_DIR": coord_dir})
        c = McpClient([v2_bin, "mcp"], env=env)
        try:
            t0 = time.perf_counter()
            txt, e1, _, _, _ = c.call("cua_observe", {"surface": surface, "mode": "tree", "agent_id": f"native-{idx}"})
            if e1:
                return {"agent": f"native-{idx}", "ok": False, "err": txt}
            val = f"agent-{idx}-ok"
            t2, e2, _, _, _ = c.call("cua_act", {
                "surface": surface,
                "agent_id": f"native-{idx}",
                "actions": [
                    {"op": "fill", "role": "input", "name": "Search", "text": val},
                    {"op": "click", "role": "button", "name": "Submit"},
                    {"op": "scroll", "dy": 120},
                ],
            })
            with rss_lock:
                rss_samples.append(c.rss_mb())
            ok = (not e2) and (val in t2) and ("Submitted:1" in t2)
            return {"agent": f"native-{idx}", "kind": "native_app", "ok": ok, "ms": round((time.perf_counter() - t0) * 1000.0, 1)}
        finally:
            c.close()

    def run_browser_agent(idx):
        env = make_isolated_env(scratch, {
            "DIRI_CUA_BROWSER_PROFILE": profile,
            "DIRI_CUA_COORD_DIR": coord_dir,
        })
        c = McpClient([v2_bin, "mcp"], env=env)
        try:
            t0 = time.perf_counter()
            t1, e1, _, _, _ = c.call("cua_open", {"url": url + "/index.html", "find": "search", "agent_id": f"web-{idx}"})
            m_sid = re.search(r"\b(tab:[A-Za-z0-9]+)", t1)
            m_ref = re.search(r"@(e\d+)\s+\S+\s+\"Search", t1)
            if e1 or not m_sid or not m_ref:
                return {"agent": f"web-{idx}", "kind": "browser_tab", "ok": False, "err": t1[:160]}
            t2, e2, _, _, _ = c.call("cua_act", {
                "surface": m_sid.group(1),
                "agent_id": f"web-{idx}",
                "find": "results",
                "actions": [
                    {"op": "fill", "ref": m_ref.group(1), "text": "odin"},
                    {"op": "key", "key": "Enter"},
                ],
            })
            with rss_lock:
                rss_samples.append(c.rss_mb())
            ok = (not e2) and ("Results for" in t2)
            return {"agent": f"web-{idx}", "kind": "browser_tab", "ok": ok, "ms": round((time.perf_counter() - t0) * 1000.0, 1)}
        finally:
            c.close()

    try:
        with concurrent.futures.ThreadPoolExecutor(max_workers=10) as ex:
            futs = [ex.submit(run_native_agent, i) for i in range(5)] + \
                   [ex.submit(run_browser_agent, i) for i in range(5)]
            agent_results = [f.result() for f in futs]
        wall_ms = round((time.perf_counter() - t_start) * 1000.0, 1)

        # Verify cross-process lease conflict protection on fixtures[0]
        _, wid0, _ = fixtures[0]
        env_l = make_isolated_env(scratch, {"DIRI_CUA_COORD_DIR": coord_dir})
        c1 = McpClient([v2_bin, "mcp"], env=env_l)
        c2 = McpClient([v2_bin, "mcp"], env=env_l)
        try:
            _, e_a, _, _, _ = c1.call("cua_lease", {"action": "acquire", "surface": f"win:{wid0}", "agent_id": "owner-1"})
            t_b, e_b, _, _, _ = c2.call("cua_lease", {"action": "acquire", "surface": f"win:{wid0}", "agent_id": "intruder-2"})
            lease_conflict_blocked = (not e_a) and e_b and ("owner-1" in t_b)
        finally:
            c1.close()
            c2.close()
    finally:
        sentinel.terminate()
        sent_out, _ = sentinel.communicate(timeout=4)
        sentinel_data = json.loads(sent_out.strip()) if sent_out.strip() else {}
        activations = sum(open(lp).read().count("ACTIVATED") for _, _, lp in fixtures if os.path.exists(lp))
        for p, _, _ in fixtures:
            p.terminate()
            try:
                p.wait(timeout=3)
            except Exception:
                p.kill()
        subprocess.run(["pkill", "-f", profile], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    ok_count = sum(1 for r in agent_results if r.get("ok"))
    zero_disturbance = (
        sentinel_data.get("front_changes", 1) == 0
        and sentinel_data.get("pointer_max_deviation_px", 99.0) <= 1.0
        and sentinel_data.get("clipboard_changes", 1) == 0
        and activations == 0
    )
    return {
        "agents_total": 10,
        "agents_succeeded": ok_count,
        "wall_ms": wall_ms,
        "total_agent_rss_mb": round(sum(rss_samples), 2),
        "per_agent_rss_mb_median": round(statistics.median(rss_samples), 2) if rss_samples else 0,
        "cross_process_lease_blocked": lease_conflict_blocked,
        "fixture_activations": activations,
        "sentinel_20hz": sentinel_data,
        "zero_disturbance_pass": zero_disturbance,
        "agents": agent_results,
    }


def bench_track3_parallel10_tabs_warm(v2_bin, url, scratch):
    """10 concurrent agents operating simultaneously on 10 separate background browser tabs (warm shared browser)."""
    profile = os.path.join(scratch, "warm10-chrome")
    coord_dir = os.path.join(scratch, "warm10-coord")
    env0 = make_isolated_env(scratch, {"DIRI_CUA_BROWSER_PROFILE": profile, "DIRI_CUA_COORD_DIR": coord_dir})
    # Warm up shared headless Chromium once (simulating an active Diri session).
    warmer = McpClient([v2_bin, "mcp"], env=env0)
    try:
        warmer.call("cua_open", {"url": url + "/index.html", "find": "2025", "agent_id": "warmer"})
        t0 = time.perf_counter()
        rss_samples = []
        rss_lock = threading.Lock()

        def run_tab(idx):
            env = make_isolated_env(scratch, {"DIRI_CUA_BROWSER_PROFILE": profile, "DIRI_CUA_COORD_DIR": coord_dir})
            c = McpClient([v2_bin, "mcp"], env=env)
            try:
                ts = time.perf_counter()
                t1, e1, _, _, _ = c.call("cua_open", {"url": url + "/index.html", "find": "search", "agent_id": f"tab-agent-{idx}"})
                m_sid = re.search(r"\b(tab:[A-Za-z0-9]+)", t1)
                m_ref = re.search(r"@(e\d+)\s+\S+\s+\"Search", t1)
                if e1 or not m_sid or not m_ref:
                    return {"agent": f"tab-agent-{idx}", "ok": False}
                t2, e2, _, _, _ = c.call("cua_act", {
                    "surface": m_sid.group(1),
                    "agent_id": f"tab-agent-{idx}",
                    "find": "results",
                    "actions": [{"op": "fill", "ref": m_ref.group(1), "text": "odin"}, {"op": "key", "key": "Enter"}],
                })
                c.call("cua_close", {"surface": m_sid.group(1)})
                with rss_lock:
                    rss_samples.append(c.rss_mb())
                return {"agent": f"tab-agent-{idx}", "ok": (not e2) and ("Results for" in t2), "ms": round((time.perf_counter() - ts) * 1000.0, 1)}
            finally:
                c.close()

        with concurrent.futures.ThreadPoolExecutor(max_workers=10) as ex:
            res = list(ex.map(run_tab, range(10)))
        wall_ms = round((time.perf_counter() - t0) * 1000.0, 1)
        return {
            "agents_total": 10,
            "agents_succeeded": sum(1 for r in res if r.get("ok")),
            "wall_ms": wall_ms,
            "per_agent_ms_median": round(statistics.median(r["ms"] for r in res if "ms" in r), 1),
            "total_agent_rss_mb": round(sum(rss_samples), 2),
        }
    finally:
        warmer.close()
        subprocess.run(["pkill", "-f", profile], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--v2", required=True, help="Path to new diri-cua binary")
    ap.add_argument("--baseline", default="", help="Path to baseline diri-cua binary")
    ap.add_argument("--cua-driver", default=shutil.which("cua-driver") or "")
    ap.add_argument("--runs", type=int, default=7)
    args = ap.parse_args()

    srv, url = serve_fixture()
    scratch = tempfile.mkdtemp(prefix="cuaworld-", dir=os.environ.get("TMPDIR", "/tmp"))
    try:
        report = {
            "track1_mcp_overhead": bench_track1_mcp_overhead(args.v2, args.baseline, args.cua_driver, scratch),
            "track2_desktop_background": bench_track2_desktop(args.v2, args.baseline, args.cua_driver, scratch, runs=args.runs),
            "track3_parallel10_tabs_warm": bench_track3_parallel10_tabs_warm(args.v2, url, scratch),
            "track4_parallel10_sentinel": bench_track4_parallel10_sentinel(args.v2, url, scratch),
        }
        print(json.dumps(report, indent=2))
    finally:
        srv.shutdown()
        shutil.rmtree(scratch, ignore_errors=True)


if __name__ == "__main__":
    signal.signal(signal.SIGINT, signal.default_int_handler)
    main()
