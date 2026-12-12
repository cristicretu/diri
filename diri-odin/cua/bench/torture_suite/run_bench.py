#!/usr/bin/env python3
"""Execution-graded Web + Native Torture Benchmark for diri-cua (Karpathy autoimprove harness).

Measures:
  1. web_dialog_atomic              — 120ms animated modal, 5 heterogeneous fields in 1 atomic batch
  2. web_dialog_auto_learn_5x       — Do dialog 2x -> auto-detect repetitive skill -> replay 5x via cua_skills
  3. web_kanban_drag                — Drag-and-drop Kanban cards across columns
  4. web_shadow_and_iframes         — Open Shadow DOM + same-origin iframe + cross-origin iframe
  5. web_scroll_confirm_upload_err  — Inner scroll 75-row pane + window.confirm + file upload + console.error
  6. web_som_unlabeled              — Unlabeled SVG toolbar via Set-of-Marks screenshot
  7. native_appkit_5field_skill     — Offscreen AppKit 5-field dialog + 5x parameterized skill replay + 0 focus steal

Usage:
  python3 run_bench.py --bin ../../build/diri-cua [--mode headless|ext] [--json out.json]
"""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import app as pulse_app


NATIVE_APP_SRC = r"""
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

@interface TorturePanel : NSPanel
@end
@implementation TorturePanel
- (NSRect)constrainFrameRect:(NSRect)r toScreen:(NSScreen *)s { (void)s; return r; }
- (BOOL)canBecomeKeyWindow { return YES; }
@end

@interface TortureApp : NSObject <NSApplicationDelegate>
@property (strong) TorturePanel *panel;
@property (strong) NSTextField *titleField;
@property (strong) NSTextField *ownerField;
@property (strong) NSTextField *notesField;
@property (strong) NSPopUpButton *priorityPop;
@property (strong) NSSlider *budgetSlider;
@property (strong) NSButton *urgentBox;
@property (strong) NSTextField *statusLabel;
@property (assign) int savedCount;
@end

@implementation TortureApp
- (void)onSave:(id)sender {
    (void)sender;
    self.savedCount += 1;
    NSString *rec = [NSString stringWithFormat:@"RECORD|%d|%@|%@|%@|%.0f|%ld|%@",
        self.savedCount,
        self.titleField.stringValue ?: @"",
        self.ownerField.stringValue ?: @"",
        self.priorityPop.titleOfSelectedItem ?: @"",
        self.budgetSlider.doubleValue,
        (long)self.urgentBox.state,
        self.notesField.stringValue ?: @""];
    self.statusLabel.stringValue = rec;
    flog(rec);
}
- (void)onMenuPing:(id)sender {
    (void)sender;
    flog(@"MENU_PING");
}
- (void)applicationDidBecomeActive:(NSNotification *)n {
    (void)n;
    flog(@"ACTIVATED");
}
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    (void)n;
    NSMenu *bar = [[NSMenu alloc] init];
    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"PulseNativeTorture"];
    appItem.submenu = appMenu;
    [bar addItem:appItem];
    NSMenuItem *recItem = [[NSMenuItem alloc] initWithTitle:@"Records" action:nil keyEquivalent:@""];
    NSMenu *recMenu = [[NSMenu alloc] initWithTitle:@"Records"];
    NSMenuItem *ping = [[NSMenuItem alloc] initWithTitle:@"Ping" action:@selector(onMenuPing:) keyEquivalent:@""];
    ping.target = self;
    [recMenu addItem:ping];
    recItem.submenu = recMenu;
    [bar addItem:recItem];
    NSApp.mainMenu = bar;

    flog([NSString stringWithFormat:@"READY pid=%d", getpid()]);
    self.panel = [[TorturePanel alloc] initWithContentRect:NSMakeRect(-20000, -20000, 520, 440)
                                                 styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskNonactivatingPanel
                                                   backing:NSBackingStoreBuffered
                                                     defer:NO];
    self.panel.title = @"PulseNativeTorture";
    self.panel.hidesOnDeactivate = NO;
    NSView *cv = self.panel.contentView;

    self.titleField = [NSTextField textFieldWithString:@""];
    self.titleField.placeholderString = @"Title";
    self.titleField.accessibilityLabel = @"Title";
    self.titleField.frame = NSMakeRect(24, 360, 320, 26);
    [cv addSubview:self.titleField];

    self.ownerField = [NSTextField textFieldWithString:@""];
    self.ownerField.placeholderString = @"Owner";
    self.ownerField.accessibilityLabel = @"Owner";
    self.ownerField.frame = NSMakeRect(24, 316, 320, 26);
    [cv addSubview:self.ownerField];

    self.notesField = [NSTextField textFieldWithString:@""];
    self.notesField.placeholderString = @"Notes";
    self.notesField.accessibilityLabel = @"Notes";
    self.notesField.frame = NSMakeRect(24, 272, 320, 26);
    [cv addSubview:self.notesField];

    self.priorityPop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(24, 228, 180, 28) pullsDown:NO];
    [self.priorityPop addItemsWithTitles:@[@"Low", @"Medium", @"High", @"Urgent"]];
    self.priorityPop.accessibilityLabel = @"Priority";
    [cv addSubview:self.priorityPop];

    self.budgetSlider = [NSSlider sliderWithValue:10 minValue:0 maxValue:100 target:nil action:nil];
    self.budgetSlider.frame = NSMakeRect(220, 232, 180, 22);
    self.budgetSlider.accessibilityLabel = @"Budget";
    [cv addSubview:self.budgetSlider];

    self.urgentBox = [NSButton checkboxWithTitle:@"Urgent" target:nil action:nil];
    self.urgentBox.frame = NSMakeRect(24, 184, 140, 24);
    [cv addSubview:self.urgentBox];

    NSButton *saveBtn = [NSButton buttonWithTitle:@"Save Record" target:self action:@selector(onSave:)];
    saveBtn.frame = NSMakeRect(24, 128, 140, 32);
    [cv addSubview:saveBtn];

    self.statusLabel = [NSTextField labelWithString:@"Idle"];
    self.statusLabel.frame = NSMakeRect(24, 60, 460, 24);
    [cv addSubview:self.statusLabel];

    [self.panel orderFrontRegardless];
    [self.panel setFrameOrigin:NSMakePoint(-20000, -20000)];
    flog([NSString stringWithFormat:@"WINDOW|%ld", (long)self.panel.windowNumber]);
    [NSTimer scheduledTimerWithTimeInterval:60 repeats:NO block:^(NSTimer *t) { (void)t; [NSApp terminate:nil]; }];
}
@end

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc < 2) return 2;
        g_log_path = [NSString stringWithUTF8String:argv[1]];
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        TortureApp *del = [[TortureApp alloc] init];
        app.delegate = del;
        [app run];
    }
    return 0;
}
"""


class McpClient:
    def __init__(self, binary, env):
        self.p = subprocess.Popen(
            [binary, "mcp"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            env=env,
            text=True,
            bufsize=1,
        )
        self.next_id = 1
        self.calls = []
        self.rpc(
            "initialize",
            {
                "protocolVersion": "2025-06-18",
                "capabilities": {},
                "clientInfo": {"name": "torture-bench"},
            },
        )

    def rpc(self, method, params):
        i = self.next_id
        self.next_id += 1
        self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": i, "method": method, "params": params}) + "\n")
        self.p.stdin.flush()
        line = self.p.stdout.readline()
        if not line:
            raise RuntimeError("diri-cua mcp exited unexpectedly")
        return json.loads(line)

    def call(self, tool, args):
        t0 = time.perf_counter()
        resp = self.rpc("tools/call", {"name": tool, "arguments": args})
        ms = (time.perf_counter() - t0) * 1000.0
        res = resp.get("result", {})
        text = "".join(c.get("text", "") for c in res.get("content", []) if c.get("type") == "text")
        images = [c for c in res.get("content", []) if c.get("type") == "image"]
        is_err = bool(res.get("isError"))
        self.calls.append(
            {
                "tool": tool,
                "ms": round(ms, 1),
                "text_bytes": len(text.encode("utf-8")),
                "images": len(images),
                "err": is_err,
            }
        )
        return text, is_err, images, ms

    def close(self):
        try:
            self.p.stdin.close()
            self.p.wait(timeout=4)
        except Exception:
            self.p.kill()


def http_json(url, method="GET", payload=None):
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Content-Type": "application/json"} if data is not None else {}
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=5) as resp:
        return json.loads(resp.read().decode("utf-8"))


def extract_surface(text):
    m = re.search(r"\b(tab:[A-Za-z0-9:_-]+|win:\d+)", text)
    return m.group(1) if m else ""


def find_ref(snapshot, pattern):
    # Support inline `[Label](@e14)` as well as block `@e7 textbox "Title"`
    m_inline = re.search(r"\[[^\]]*" + pattern.strip('"') + r"[^\]]*\]\(@((?:f\d+)?e\d+|\d+)\)", snapshot, re.IGNORECASE)
    if m_inline:
        return m_inline.group(1)
    for line in snapshot.splitlines():
        if re.search(pattern, line, re.IGNORECASE):
            m = re.search(r"@((?:f\d+)?e\d+|\d+)", line)
            if m:
                return m.group(1)
    return ""


def reset_app(base_url):
    http_json(base_url + "/api/reset", method="POST", payload={})


def get_state(base_url):
    return http_json(base_url + "/api/state")


def run_challenge_1_dialog_atomic(mcp: McpClient, base_url: str):
    """Test 1: Click New Issue (120ms animated modal) + fill 5 heterogeneous fields + submit in 1 atomic batch."""
    reset_app(base_url)
    t0 = time.perf_counter()
    start_calls = len(mcp.calls)

    txt, err, _, open_ms = mcp.call("cua_open", {"url": base_url})
    sid = extract_surface(txt)
    if err or not sid:
        return {"ok": False, "ms": round((time.perf_counter() - t0) * 1000, 1), "error": f"cua_open failed: {txt[:180]}"}

    # Try the full 5-field animated modal workflow in ONE atomic cua_act call!
    actions = [
        {"op": "click", "role": "button", "name": "New Issue"},
        {"op": "fill", "role": "textbox", "name": "Title", "text": "Migrate TLS certificates"},
        {"op": "select", "role": "combobox", "name": "Assignee", "text": "Priya Nair"},
        {"op": "select", "role": "select", "name": "Priority", "text": "Urgent"},
        {"op": "fill", "role": "textbox", "name": "Due Date", "text": "2026-12-20"},
        {"op": "click", "role": "switch", "name": "Urgent"},
        {"op": "fill", "role": "textbox", "name": "Description", "text": "Rotate all edge certs before Q1.", "mode": "start"},
        {"op": "click", "role": "button", "name": "Create Issue"},
    ]
    act_txt, act_err, _, act_ms = mcp.call(
        "cua_act",
        {"surface": sid, "actions": actions, "wait_for": "Migrate TLS certificates"},
    )
    time.sleep(0.15)
    st = get_state(base_url)
    issues = st.get("issues", [])
    ok = False
    reasons = []
    if len(issues) != 1:
        reasons.append(f"expected 1 issue, got {len(issues)} (act_err={act_err}: {act_txt[:200]})")
    else:
        it = issues[0]
        if it.get("title") != "Migrate TLS certificates":
            reasons.append(f"title={it.get('title')!r}")
        if it.get("assignee") != "Priya Nair":
            reasons.append(f"assignee={it.get('assignee')!r}")
        if it.get("priority") != "Urgent":
            reasons.append(f"priority={it.get('priority')!r}")
        if it.get("dueDate") != "2026-12-20":
            reasons.append(f"dueDate={it.get('dueDate')!r}")
        if it.get("urgent") is not True:
            reasons.append(f"urgent={it.get('urgent')!r}")
        desc = it.get("description", "")
        if "Rotate all edge certs before Q1." not in desc or "Filed via PulseOps" not in desc:
            reasons.append(f"description={desc!r}")
        ok = len(reasons) == 0

    mcp.call("cua_close", {"surface": sid})
    total_ms = round((time.perf_counter() - t0) * 1000, 1)
    return {
        "ok": ok,
        "ms": total_ms,
        "open_ms": round(open_ms, 1),
        "act_ms": round(act_ms, 1),
        "calls": len(mcp.calls) - start_calls,
        "bytes": sum(c["text_bytes"] for c in mcp.calls[start_calls:]),
        "reasons": reasons,
    }


def run_challenge_2_auto_learn_skill_5x(mcp: McpClient, base_url: str):
    """Test 2: Do the 5-field dialog 2x with different inputs -> auto-detect repetitive skill -> replay 5x in 1 call."""
    reset_app(base_url)
    t0 = time.perf_counter()
    start_calls = len(mcp.calls)

    txt, err, _, _ = mcp.call("cua_open", {"url": base_url})
    sid = extract_surface(txt)
    if err or not sid:
        return {"ok": False, "ms": 0, "error": f"cua_open failed: {txt[:180]}"}

    seed_items = [
        ("Audit IAM roles", "Elena Vance", "High", "2026-12-18", "Check prod admin roles."),
        ("Upgrade Redis 8", "Marcus Chen", "Medium", "2026-12-22", "Plan rolling failover."),
    ]
    cold_times = []
    last_act_txt = ""
    for title, assignee, prio, due, desc in seed_items:
        ct0 = time.perf_counter()
        last_act_txt, _, _, _ = mcp.call(
            "cua_act",
            {
                "surface": sid,
                "actions": [
                    {"op": "click", "role": "button", "name": "New Issue"},
                    {"op": "fill", "role": "textbox", "name": "Title", "text": title},
                    {"op": "select", "role": "combobox", "name": "Assignee", "text": assignee},
                    {"op": "select", "role": "select", "name": "Priority", "text": prio},
                    {"op": "fill", "role": "textbox", "name": "Due Date", "text": due},
                    {"op": "fill", "role": "textbox", "name": "Description", "text": desc, "mode": "start"},
                    {"op": "click", "role": "button", "name": "Create Issue"},
                ],
                "wait_for": title,
            },
        )
        cold_times.append((time.perf_counter() - ct0) * 1000.0)

    # Check whether passive repetition detection discovered the parameterized workflow!
    det_txt, det_err, _, _ = mcp.call("cua_skills", {"action": "detected"})
    detected_hint = "skill_detected" in last_act_txt
    reasons = []
    if det_err or '"detected":true' not in det_txt.replace(" ", ""):
        reasons.append(f"auto-detect did not fire (hint={detected_hint}, det={det_txt[:220]})")
        mcp.call("cua_close", {"surface": sid})
        return {
            "ok": False,
            "ms": round((time.perf_counter() - t0) * 1000, 1),
            "detected_hint": detected_hint,
            "reasons": reasons,
        }

    # Save detected parameterized skill in 1 call (no manual JSON authoring!)
    save_txt, save_err, _, _ = mcp.call(
        "cua_skills",
        {
            "action": "save_detected",
            "name": "create_pulse_issue",
            "goal": "Open New Issue dialog, fill 5 fields, and create issue",
            "verify": "none",
        },
    )
    if save_err:
        reasons.append(f"save_detected failed: {save_txt[:220]}")
        mcp.call("cua_close", {"surface": sid})
        return {"ok": False, "ms": round((time.perf_counter() - t0) * 1000, 1), "reasons": reasons}

    # Extract parameter names & app id returned by save_detected
    try:
        save_obj = json.loads(save_txt)
    except Exception:
        save_obj = {}
    app_id = save_obj.get("app", "")
    param_names = [p.get("name") if isinstance(p, dict) else p for p in save_obj.get("params", [])]
    if len(param_names) < 5:
        reasons.append(f"expected >=5 auto-inferred params, got {param_names}")

    # Replay 5 brand-new issues in ONE zero-LLM skill batch!
    batch_rows = [
        ("Patch OpenSSL", "Priya Nair", "Urgent", "2026-12-23", "Apply CVE fix across nodes."),
        ("Archive Q3 metrics", "Tomasz Kowalski", "Low", "2026-12-24", "Move cold partitions to S3."),
        ("Enable HTTP/3", "Nadia Okafor", "Medium", "2026-12-25", "Roll out QUIC on edge."),
        ("Verify backup restore", "Elena Vance", "High", "2026-12-26", "Run staging DR drill."),
        ("Prune stale tokens", "Marcus Chen", "Low", "2026-12-27", "Revoke keys older than 90d."),
    ]
    args_list = []
    for row in batch_rows:
        item = {}
        for idx, pname in enumerate(param_names[:5]):
            item[pname] = row[idx]
        args_list.append(item)

    rt0 = time.perf_counter()
    run_txt, run_err, _, replay_ms = mcp.call(
        "cua_skills",
        {"action": "run", "app": app_id, "skill": "create_pulse_issue", "args_list": args_list},
    )
    replay_wall_ms = (time.perf_counter() - rt0) * 1000.0
    time.sleep(0.15)

    st = get_state(base_url)
    issues = st.get("issues", [])
    if run_err:
        reasons.append(f"skill run err: {run_txt[:240]}")
    if len(issues) != 7:
        reasons.append(f"expected 7 total issues (2 seed + 5 replayed), got {len(issues)}")
    else:
        for idx, (title, assignee, prio, due, desc) in enumerate(batch_rows):
            got = issues[2 + idx]
            if (
                got.get("title") != title
                or got.get("assignee") != assignee
                or got.get("priority") != prio
                or got.get("dueDate") != due
                or desc not in got.get("description", "")
                or "Filed via PulseOps" not in got.get("description", "")
            ):
                reasons.append(f"replayed[{idx}] mismatch: {got}")

    mcp.call("cua_close", {"surface": sid})
    avg_cold = sum(cold_times) / max(1, len(cold_times))
    per_replay = replay_wall_ms / 5.0
    return {
        "ok": len(reasons) == 0,
        "ms": round((time.perf_counter() - t0) * 1000, 1),
        "cold_per_issue_ms": round(avg_cold, 1),
        "replay_5x_ms": round(replay_wall_ms, 1),
        "replay_per_issue_ms": round(per_replay, 1),
        "detected_hint": detected_hint,
        "params": param_names,
        "calls": len(mcp.calls) - start_calls,
        "reasons": reasons,
    }


def run_challenge_3_kanban_drag(mcp: McpClient, base_url: str):
    """Test 3: Drag-and-drop Kanban cards across columns by semantic/ref target."""
    reset_app(base_url)
    t0 = time.perf_counter()
    start_calls = len(mcp.calls)

    txt, err, _, _ = mcp.call("cua_open", {"url": base_url})
    sid = extract_surface(txt)
    if err or not sid:
        return {"ok": False, "ms": 0, "error": txt[:180]}

    act_txt, act_err, _, _ = mcp.call(
        "cua_act",
        {
            "surface": sid,
            "actions": [
                {"op": "click", "role": "button", "name": "Board"},
                {"op": "drag", "from_name": "OPS-101 Audit SSL certs", "to_name": "In Progress"},
                {"op": "drag", "from_name": "OPS-102 Rotate staging keys", "to_name": "Done"},
            ],
        },
    )
    time.sleep(0.15)
    board = get_state(base_url).get("board", {})
    reasons = []
    if board.get("OPS-101") != "In Progress":
        reasons.append(f"OPS-101={board.get('OPS-101')!r} (act={act_txt[:180]})")
    if board.get("OPS-102") != "Done":
        reasons.append(f"OPS-102={board.get('OPS-102')!r}")

    mcp.call("cua_close", {"surface": sid})
    return {
        "ok": len(reasons) == 0,
        "ms": round((time.perf_counter() - t0) * 1000, 1),
        "calls": len(mcp.calls) - start_calls,
        "reasons": reasons,
    }


def run_challenge_4_shadow_and_iframes(mcp: McpClient, base_url: str):
    """Test 4: Open Shadow DOM + same-origin iframe + cross-origin iframe."""
    reset_app(base_url)
    t0 = time.perf_counter()
    start_calls = len(mcp.calls)

    txt, err, _, _ = mcp.call("cua_open", {"url": base_url})
    sid = extract_surface(txt)
    if err or not sid:
        return {"ok": False, "ms": 0, "error": txt[:180]}

    obs_txt, _, _, _ = mcp.call(
        "cua_act",
        {"surface": sid, "actions": [{"op": "click", "role": "button", "name": "Embeds"}]},
    )
    time.sleep(0.25)
    snap, _, _, _ = mcp.call("cua_observe", {"surface": sid, "mode": "snapshot"})

    # Fill Shadow DOM + same-origin iframe + cross-origin iframe
    x_inp = find_ref(snap, r"External Approver")
    x_btn = find_ref(snap, r'button.*"Approve"')

    actions = [
        {"op": "fill", "role": "textbox", "name": "Shadow Note", "text": "shadow-verified"},
        {"op": "click", "role": "button", "name": "Save Note"},
        {"op": "fill", "role": "textbox", "name": "Cost Center", "text": "CC-9042"},
        {"op": "click", "role": "button", "name": "Apply Code"},
    ]
    if x_inp and x_btn:
        actions.append({"op": "fill", "ref": x_inp, "text": "Nadia Okafor"})
        actions.append({"op": "click", "ref": x_btn})
    else:
        actions.append({"op": "fill", "role": "textbox", "name": "External Approver", "text": "Nadia Okafor"})
        actions.append({"op": "click", "role": "button", "name": "Approve"})

    act_txt, _, _, _ = mcp.call("cua_act", {"surface": sid, "actions": actions})
    time.sleep(0.2)
    st = get_state(base_url)
    reasons = []
    if "shadow-verified" not in st.get("shadow_notes", []):
        reasons.append(f"shadow_notes={st.get('shadow_notes')}")
    if "CC-9042" not in st.get("billing_codes", []):
        reasons.append(f"billing_codes={st.get('billing_codes')}")
    if "Nadia Okafor" not in st.get("cross_origin_approvals", []):
        reasons.append(f"cross_origin_approvals={st.get('cross_origin_approvals')} (x_inp={x_inp!r}, x_btn={x_btn!r})")

    mcp.call("cua_close", {"surface": sid})
    return {
        "ok": len(reasons) == 0,
        "ms": round((time.perf_counter() - t0) * 1000, 1),
        "calls": len(mcp.calls) - start_calls,
        "reasons": reasons,
    }


def run_challenge_5_scroll_confirm_upload_console(mcp: McpClient, base_url: str, tmpdir: str):
    """Test 5: Inner scrollable pane + window.confirm + file upload + console.error capture."""
    reset_app(base_url)
    t0 = time.perf_counter()
    start_calls = len(mcp.calls)

    report_path = os.path.join(tmpdir, "audit-report.txt")
    with open(report_path, "w") as f:
        f.write("PulseOps verification payload 12345")

    txt, err, _, _ = mcp.call("cua_open", {"url": base_url})
    sid = extract_surface(txt)
    if err or not sid:
        return {"ok": False, "ms": 0, "error": txt[:180]}

    # Switch to Logs, upload file, accept confirm on ROW-60, trigger diagnostic error
    act_txt, _, _, _ = mcp.call(
        "cua_act",
        {
            "surface": sid,
            "actions": [
                {"op": "click", "role": "button", "name": "Logs"},
                {"op": "upload", "role": "textbox", "name": "Attach Report", "paths": [report_path]},
                {"op": "dialog", "accept": True},
                {"op": "click", "role": "button", "name": "Archive ROW-60"},
                {"op": "click", "role": "button", "name": "Trigger Diagnostic"},
            ],
        },
    )
    time.sleep(0.2)
    con_txt, _, _, _ = mcp.call("cua_observe", {"surface": sid, "mode": "console"})
    st = get_state(base_url)
    reasons = []
    if not any(u.get("name") == "audit-report.txt" and u.get("size") == 35 for u in st.get("uploads", [])):
        reasons.append(f"uploads={st.get('uploads')}")
    if "ROW-60" not in st.get("archived_rows", []):
        reasons.append(f"archived_rows={st.get('archived_rows')} (act={act_txt[:180]})")
    if "PULSE_ERR_409" not in con_txt:
        reasons.append(f"console missing PULSE_ERR_409: {con_txt[:180]}")

    mcp.call("cua_close", {"surface": sid})
    return {
        "ok": len(reasons) == 0,
        "ms": round((time.perf_counter() - t0) * 1000, 1),
        "calls": len(mcp.calls) - start_calls,
        "reasons": reasons,
    }


def run_challenge_6_som_unlabeled(mcp: McpClient, base_url: str):
    """Test 6: Unlabeled SVG icon toolbar via Set-of-Marks screenshot."""
    reset_app(base_url)
    t0 = time.perf_counter()
    start_calls = len(mcp.calls)

    txt, err, _, _ = mcp.call("cua_open", {"url": base_url})
    sid = extract_surface(txt)
    if err or not sid:
        return {"ok": False, "ms": 0, "error": txt[:180]}

    mcp.call("cua_act", {"surface": sid, "actions": [{"op": "click", "role": "button", "name": "Controls"}]})
    som_txt, som_err, imgs, _ = mcp.call("cua_observe", {"surface": sid, "mode": "screenshot", "annotate": True})
    # Find the 3 unlabeled icon buttons (after the 5 nav buttons) or click via nth
    # In Controls view, the 3 unlabeled buttons have empty label; click the 3rd icon button.
    snap, _, _, _ = mcp.call("cua_observe", {"surface": sid, "mode": "snapshot"})
    icon_refs = []
    for line in snap.splitlines():
        if re.search(r'@e\d+\s+button\s+""', line) or re.search(r"@e\d+\s+button\s*$", line):
            m = re.search(r"@(e\d+)", line)
            if m:
                icon_refs.append(m.group(1))
    reasons = []
    if som_err or len(imgs) == 0:
        reasons.append(f"SoM screenshot missing image (err={som_err})")
    if len(icon_refs) >= 3:
        mcp.call("cua_act", {"surface": sid, "actions": [{"op": "click", "ref": icon_refs[2]}]})
        time.sleep(0.15)
    else:
        reasons.append(f"expected >=3 unlabeled icon buttons in snapshot, found {icon_refs}")

    st = get_state(base_url)
    if st.get("deploy_clicks") != 1:
        reasons.append(f"deploy_clicks={st.get('deploy_clicks')} (icon_refs={icon_refs})")

    mcp.call("cua_close", {"surface": sid})
    return {
        "ok": len(reasons) == 0,
        "ms": round((time.perf_counter() - t0) * 1000, 1),
        "calls": len(mcp.calls) - start_calls,
        "reasons": reasons,
    }


def run_challenge_7_native_appkit_5field_skill(mcp: McpClient, tmpdir: str):
    """Test 7: Offscreen non-activating AppKit 5-field dialog + parameterized skill 5x replay + 0 focus steal."""
    t0 = time.perf_counter()
    start_calls = len(mcp.calls)
    src = os.path.join(tmpdir, "torture_native.m")
    app_dir = os.path.join(tmpdir, "PulseNativeTorture.app")
    macos_dir = os.path.join(app_dir, "Contents", "MacOS")
    os.makedirs(macos_dir, exist_ok=True)
    app_bin = os.path.join(macos_dir, "PulseNativeTorture")
    log_path = os.path.join(tmpdir, "native.log")
    plist = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.pulse.native.torture</string>
<key>CFBundleName</key><string>PulseNativeTorture</string>
<key>CFBundleExecutable</key><string>PulseNativeTorture</string>
<key>CFBundleVersion</key><string>1.0</string>
<key>LSUIElement</key><true/>
</dict></plist>"""
    with open(os.path.join(app_dir, "Contents", "Info.plist"), "w") as f:
        f.write(plist)
    with open(src, "w") as f:
        f.write(NATIVE_APP_SRC)
    cc = subprocess.run(
        ["clang", "-fobjc-arc", "-framework", "Cocoa", src, "-o", app_bin],
        capture_output=True,
        text=True,
    )
    if cc.returncode != 0:
        return {"ok": False, "ms": 0, "reasons": [f"clang failed: {cc.stderr[:200]}"]}

    proc = subprocess.Popen([app_bin, log_path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        # Wait for READY + WINDOW
        pid = None
        wid = None
        for _ in range(80):
            if os.path.exists(log_path):
                txt = open(log_path).read()
                m = re.search(r"READY pid=(\d+)", txt)
                w = re.search(r"WINDOW\|(\d+)", txt)
                if m:
                    pid = int(m.group(1))
                if w:
                    wid = int(w.group(1))
                if pid and wid:
                    break
            time.sleep(0.05)
        if not pid or not wid:
            return {"ok": False, "ms": 0, "reasons": ["native fixture did not start"]}
        time.sleep(0.15)
        sid = f"win:{wid}"

        # Test background native menu bar + NSPopUpButton + NSSlider + NSButton checkbox (0 focus steal!)
        menu_txt, menu_err, _, _ = mcp.call(
            "cua_act",
            {
                "surface": sid,
                "actions": [
                    {"op": "menu", "path": "Records > Ping"},
                    {"op": "select", "role": "select", "name": "Priority", "text": "High"},
                    {"op": "fill", "role": "slider", "name": "Budget", "text": "80"},
                    {"op": "fill", "role": "checkbox", "name": "Urgent", "text": "true"},
                ],
            },
        )

        # Do 2 runs via cua_act to test native background execution + auto-detection!
        for title, owner, notes in [
            ("Deploy v2", "Elena", "Canary first"),
            ("Rotate keys", "Marcus", "EU region"),
        ]:
            mcp.call(
                "cua_act",
                {
                    "surface": sid,
                    "actions": [
                        {"op": "fill", "role": "input", "name": "Title", "text": title},
                        {"op": "fill", "role": "input", "name": "Owner", "text": owner},
                        {"op": "fill", "role": "input", "name": "Notes", "text": notes},
                        {"op": "click", "role": "button", "name": "Save Record"},
                    ],
                },
            )

        # Save a parameterized native skill (or use save_detected if available) and replay 5x!
        det_txt, det_err, _, _ = mcp.call("cua_skills", {"action": "detected"})
        auto_detected = (not det_err) and ('"detected":true' in det_txt.replace(" ", ""))
        if auto_detected:
            sv_txt, sv_err, _, _ = mcp.call(
                "cua_skills",
                {"action": "save_detected", "name": "save_native_record", "verify": "none"},
            )
            sv_obj = json.loads(sv_txt) if not sv_err else {}
            app_key = sv_obj.get("app", "PulseNativeTorture")
            pnames = [p.get("name") if isinstance(p, dict) else p for p in sv_obj.get("params", [])]
        else:
            pnames = ["title", "owner", "notes"]
            app_key = "com.pulse.native.torture"
            sv_txt, sv_err, _, _ = mcp.call(
                "cua_skills",
                {
                    "action": "save",
                    "verify": "none",
                    "skill": {
                        "name": "save_native_record",
                        "app": {"bundle_id": app_key, "name": "PulseNativeTorture"},
                        "goal": "Fill and save a native record",
                        "params": [
                            {"name": "title", "kind": "string"},
                            {"name": "owner", "kind": "string"},
                            {"name": "notes", "kind": "string"},
                        ],
                        "steps": [
                            {"op": "fill", "role": "input", "name": "Title", "text": "{title}"},
                            {"op": "fill", "role": "input", "name": "Owner", "text": "{owner}"},
                            {"op": "fill", "role": "input", "name": "Notes", "text": "{notes}"},
                            {"op": "click", "role": "button", "name": "Save Record"},
                        ],
                    },
                },
            )

        rows = [
            ("Item 3", "Priya", "Check disk"),
            ("Item 4", "Tomasz", "Audit logs"),
            ("Item 5", "Nadia", "Scale workers"),
            ("Item 6", "Elena", "Warm cache"),
            ("Item 7", "Marcus", "Close sprint"),
        ]
        args_list = [{pnames[0]: r[0], pnames[1]: r[1], pnames[2]: r[2]} for r in rows] if len(pnames) >= 3 else []
        rt0 = time.perf_counter()
        run_txt, run_err, _, _ = mcp.call(
            "cua_skills",
            {"action": "run", "app": app_key, "skill": "save_native_record", "args_list": args_list},
        )
        replay_ms = (time.perf_counter() - rt0) * 1000.0
        time.sleep(0.15)

        log_text = open(log_path).read() if os.path.exists(log_path) else ""
        records = [l for l in log_text.splitlines() if l.startswith("RECORD|")]
        activated = "ACTIVATED" in log_text
        menu_ok = "MENU_PING" in log_text
        controls_ok = any("|High|80|1|" in r for r in records)
        reasons = []
        if activated:
            reasons.append("NATIVE APP STOLE FOCUS (applicationDidBecomeActive fired!)")
        if menu_err or not menu_ok:
            reasons.append(f"native menu/controls failed (menu_ok={menu_ok}, err={menu_err}, txt={menu_txt[:180]})")
        if not controls_ok:
            reasons.append(f"expected Priority=High, Budget=80, Urgent=1 in records: {records[:2]}")
        if run_err:
            reasons.append(f"skill run failed: {run_txt[:220]}")
        if len(records) < 7:
            reasons.append(f"expected 7 saved records (2 cold + 5 skill), got {len(records)}: {records}")
        return {
            "ok": len(reasons) == 0,
            "ms": round((time.perf_counter() - t0) * 1000, 1),
            "replay_5x_ms": round(replay_ms, 1),
            "auto_detected": auto_detected,
            "menu_ok": menu_ok,
            "popup_slider_checkbox_ok": controls_ok,
            "focus_stolen": activated,
            "records": len(records),
            "calls": len(mcp.calls) - start_calls,
            "reasons": reasons,
        }
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=2)
        except Exception:
            proc.kill()


def run_challenge_8_self_heal_and_proactive_hint(mcp: McpClient, base_url: str):
    """Test 8: Proactive [saved_skills] hint on cua_open + self-healing replay on drifted UI labels!"""
    reset_app(base_url)
    t0 = time.perf_counter()
    start_calls = len(mcp.calls)

    # Open the drifted UI variant ("Assigned To", "Target Date", "Submit Issue")
    # where `create_pulse_issue` was previously saved by Challenge 2!
    txt, err, _, _ = mcp.call("cua_open", {"url": base_url + "/drifted"})
    sid = extract_surface(txt)
    if err or not sid:
        return {"ok": False, "ms": 0, "reasons": [f"cua_open failed: {txt[:180]}"]}

    reasons = []
    if "[saved_skills" not in txt or "create_pulse_issue" not in txt:
        reasons.append(f"missing proactive [saved_skills] hint on cua_open: {txt[-220:]}")

    run_txt, run_err, _, _ = mcp.call(
        "cua_skills",
        {
            "action": "run",
            "app": "web.127.0.0.1",
            "skill": "create_pulse_issue",
            "args": {
                "title": "Self-healed after UI rename",
                "assignee": "Priya Nair",
                "priority": "High",
                "due_date": "2026-12-30",
                "description": "Survived label drift with 0 LLM calls.",
            },
        },
    )
    time.sleep(0.15)
    st = get_state(base_url)
    issues = st.get("issues", [])
    if run_err:
        reasons.append(f"self-heal replay failed: {run_txt[:240]}")
    elif len(issues) != 1:
        reasons.append(f"expected 1 self-healed issue, got {len(issues)}")
    else:
        it = issues[0]
        if (
            it.get("title") != "Self-healed after UI rename"
            or it.get("assignee") != "Priya Nair"
            or it.get("priority") != "High"
            or it.get("dueDate") != "2026-12-30"
            or "Survived label drift" not in it.get("description", "")
        ):
            reasons.append(f"self-healed mismatch: {it}")

    mcp.call("cua_close", {"surface": sid})
    return {
        "ok": len(reasons) == 0,
        "ms": round((time.perf_counter() - t0) * 1000, 1),
        "calls": len(mcp.calls) - start_calls,
        "reasons": reasons,
    }


def run_challenge_9_split_ref_auto_learn(mcp: McpClient, base_url: str):
    """Test 9: Real-agent split-call @ref workflow -> passive auto-detect -> durable skill replay."""
    reset_app(base_url)
    t0 = time.perf_counter()
    start_calls = len(mcp.calls)

    txt, err, _, _ = mcp.call("cua_open", {"url": base_url})
    sid = extract_surface(txt)
    if err or not sid:
        return {"ok": False, "ms": 0, "reasons": [f"cua_open failed: {txt[:180]}"]}

    new_btn_ref = find_ref(txt, r'button\s+"New Issue"')
    reasons = []
    if not new_btn_ref:
        reasons.append("could not find New Issue @ref")
        mcp.call("cua_close", {"surface": sid})
        return {"ok": False, "ms": 0, "reasons": reasons}

    last_txt = ""
    # Perform 2 issues split across 3 separate cua_act calls each using pure @eN refs!
    for title, prio, due in [
        ("Split ref task A", "High", "2026-12-28"),
        ("Split ref task B", "Low", "2026-12-29"),
    ]:
        # Step A: click New Issue by @ref -> returns + @eN diff for modal inputs
        d1, e1, _, _ = mcp.call("cua_act", {"surface": sid, "actions": [{"op": "click", "ref": new_btn_ref}]})
        if e1:
            reasons.append(f"split click failed: {d1[:160]}")
            break
        r_title = find_ref(d1, r'"Title"')
        r_prio = find_ref(d1, r'"Priority"')
        r_due = find_ref(d1, r'"Due Date"')
        r_create = find_ref(d1, r'"Create Issue"')
        if not (r_title and r_prio and r_due and r_create):
            # Fallback to observe if modal already rendered earlier
            snap, _, _, _ = mcp.call("cua_observe", {"surface": sid, "mode": "snapshot"})
            r_title = r_title or find_ref(snap, r'"Title"')
            r_prio = r_prio or find_ref(snap, r'"Priority"')
            r_due = r_due or find_ref(snap, r'"Due Date"')
            r_create = r_create or find_ref(snap, r'"Create Issue"')
        # Step B: fill Title & select Priority & fill Due Date by @ref
        mcp.call(
            "cua_act",
            {
                "surface": sid,
                "actions": [
                    {"op": "fill", "ref": r_title, "text": title},
                    {"op": "select", "ref": r_prio, "text": prio},
                    {"op": "fill", "ref": r_due, "text": due},
                ],
            },
        )
        # Step C: submit by @ref
        last_txt, _, _, _ = mcp.call(
            "cua_act",
            {"surface": sid, "actions": [{"op": "click", "ref": r_create}], "wait_for": title},
        )

    det_txt, det_err, _, _ = mcp.call("cua_skills", {"action": "detected"})
    if det_err or '"detected":true' not in det_txt.replace(" ", ""):
        reasons.append(f"split @ref auto-detect failed (hint={'skill_detected' in last_txt}, det={det_txt[:220]})")
    else:
        sv_txt, sv_err, _, _ = mcp.call(
            "cua_skills",
            {"action": "save_detected", "name": "split_ref_issue", "verify": "none"},
        )
        if sv_err:
            reasons.append(f"save_detected failed: {sv_txt[:180]}")
        else:
            sv_obj = json.loads(sv_txt)
            app_id = sv_obj.get("app", "web.127.0.0.1")
            pnames = [p.get("name") if isinstance(p, dict) else p for p in sv_obj.get("params", [])]
            if len(pnames) < 3:
                reasons.append(f"expected >=3 params from split @ref workflow, got {pnames}")
            else:
                run_txt, run_err, _, _ = mcp.call(
                    "cua_skills",
                    {
                        "action": "run",
                        "app": app_id,
                        "skill": "split_ref_issue",
                        "args_list": [
                            {pnames[0]: "Split replay 1", pnames[1]: "Urgent", pnames[2]: "2026-12-30"},
                            {pnames[0]: "Split replay 2", pnames[1]: "Medium", pnames[2]: "2026-12-31"},
                        ],
                    },
                )
                time.sleep(0.15)
                st = get_state(base_url)
                if run_err or len(st.get("issues", [])) != 4:
                    reasons.append(f"expected 4 total issues after split replay, got {len(st.get('issues', []))} (err={run_err}, {run_txt[:180]})")

    mcp.call("cua_close", {"surface": sid})
    return {
        "ok": len(reasons) == 0,
        "ms": round((time.perf_counter() - t0) * 1000, 1),
        "calls": len(mcp.calls) - start_calls,
        "reasons": reasons,
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", required=True, help="Path to diri-cua binary")
    ap.add_argument("--mode", choices=["headless", "ext"], default="headless")
    ap.add_argument("--json", default="", help="Optional path to write JSON report")
    ap.add_argument("--only", default="", help="Comma-separated challenge filter")
    args = ap.parse_args()

    only = set(x.strip() for x in args.only.split(",") if x.strip())
    tmpdir = tempfile.mkdtemp(prefix="diri-cua-torture-")
    m_srv, x_srv, base_url, x_url = pulse_app.start_servers(0)
    env = os.environ.copy()
    env["DIRI_CUA_SKILLS_DIR"] = os.path.join(tmpdir, "skills")
    env["DIRI_CUA_RECORDINGS_DIR"] = os.path.join(tmpdir, "recordings")
    env["DIRI_CUA_FAST_WORKER"] = "1"
    if args.mode == "headless":
        env["DIRI_CUA_BRIDGE_DIR"] = os.path.join(tmpdir, "no-ext")
        env["DIRI_CUA_BROWSER_PROFILE"] = os.path.join(tmpdir, "chrome-profile")

    mcp = McpClient(args.bin, env)
    results = {}
    try:
        suite = [
            ("1_dialog_atomic", lambda: run_challenge_1_dialog_atomic(mcp, base_url)),
            ("2_auto_learn_skill_5x", lambda: run_challenge_2_auto_learn_skill_5x(mcp, base_url)),
            ("3_kanban_drag", lambda: run_challenge_3_kanban_drag(mcp, base_url)),
            ("4_shadow_and_iframes", lambda: run_challenge_4_shadow_and_iframes(mcp, base_url)),
            ("5_scroll_confirm_upload_err", lambda: run_challenge_5_scroll_confirm_upload_console(mcp, base_url, tmpdir)),
            ("6_som_unlabeled", lambda: run_challenge_6_som_unlabeled(mcp, base_url)),
            ("7_native_appkit_skill_5x", lambda: run_challenge_7_native_appkit_5field_skill(mcp, tmpdir)),
            ("8_self_heal_and_open_hint", lambda: run_challenge_8_self_heal_and_proactive_hint(mcp, base_url)),
            ("9_split_ref_auto_learn", lambda: run_challenge_9_split_ref_auto_learn(mcp, base_url)),
        ]
        for name, fn in suite:
            if only and name not in only:
                continue
            try:
                results[name] = fn()
            except Exception as e:
                results[name] = {"ok": False, "ms": 0, "reasons": [f"exception: {e}"]}
            r = results[name]
            status = "PASS" if r.get("ok") else "FAIL"
            extra = ""
            if not r.get("ok") and r.get("reasons"):
                extra = " — " + "; ".join(str(x) for x in r["reasons"])[:180]
            elif "replay_5x_ms" in r:
                extra = f" (replay_5x={r['replay_5x_ms']}ms)"
            print(f"[{status}] {name:30s} {r.get('ms', 0):7.1f} ms{extra}", flush=True)
    finally:
        mcp.close()
        m_srv.shutdown()
        x_srv.shutdown()
        shutil.rmtree(tmpdir, ignore_errors=True)

    passed = sum(1 for r in results.values() if r.get("ok"))
    total = len(results)
    print(f"\nSCORE: {passed}/{total} passed (mode={args.mode})", flush=True)
    report = {"mode": args.mode, "passed": passed, "total": total, "results": results}
    if args.json:
        with open(args.json, "w") as f:
            json.dump(report, f, indent=2)
    sys.exit(0 if passed == total else 1)


if __name__ == "__main__":
    main()
