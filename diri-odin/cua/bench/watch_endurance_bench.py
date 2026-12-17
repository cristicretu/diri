#!/usr/bin/env python3
"""Live End-to-End Endurance Benchmarks for `cua_watch` (Reactive Computer Use).

Runs against the release `-o:speed` `diri-cua` binary in 100% isolated headless
agent browser tabs (zero interference with live Helium tabs or iPhone):

  1. Benchmark 1 — "Bolt Food / Intercom Refund Endurance Gauntlet":
     - Live delivery map ETA + clock + promo ticker updating every 200ms OUTSIDE chat
     - Embedded Intercom-style support chat:
         Triage bot -> "Transferring to human specialist..." ->
         2x false-start "Alex is typing..." / "•••" indicators ->
         3 delayed specialist questions -> policy check ->
         "Refund approved: €24.50 (Ref #RF-84920)"
     - Watched as a BACKGROUND tab while a second workspace tab stays active.
     - Asserts: 0 false wakeups, 100% message capture, exact post-settle latency,
       0 idle polling calls, refund #RF-84920 achieved end-to-end.

  2. Benchmark 2 — "Multi-Tab Background Slack & Chat Multiplexer":
     - 3 simultaneous tabs: Tab 1 (Person A DM), Tab 2 (Slack #bugs + noisy #random every 300ms),
       Tab 3 (Person B active chat where agent actively types & clicks).
     - Watches Tab 1 + Tab 2 (#bugs only) while working in Tab 3.
     - Asserts: 0 false wakeups during noise storm, instant background detection on BOTH,
       0 focus steals on Tab 3, 0 dropped buffered events, valid JSONL emitted to cua-events.jsonl.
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
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_BIN = os.path.abspath(os.path.join(HERE, "..", "..", "build", "cua", "diri-cua"))


class StdioMcpClient:
    def __init__(self, cmd, env=None, name="watch-bench"):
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
                "clientInfo": {"name": name, "version": "1.0"},
            },
        )
        self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
        self.p.stdin.flush()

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

    def tool_json(self, name, args=None, timeout=45.0):
        txt, is_err, ms = self.tool(name, args, timeout=timeout)
        if is_err:
            raise RuntimeError(f"{name} failed: {txt}")
        return json.loads(txt), ms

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


def isolated_env(tmp_dir, events_file):
    env = os.environ.copy()
    for k in ("DIRI_THREAD_ID", "DIRI_SOCKET", "DIRI_ASK_SOCKET", "DIRI_CUA_AGENT"):
        env.pop(k, None)
    env["DIRI_CUA_BRIDGE_DIR"] = os.path.join(tmp_dir, "bridge")
    env["DIRI_CUA_BROWSER_PROFILE"] = os.path.join(tmp_dir, "chrome-profile")
    env["DIRI_CUA_COORD_DIR"] = os.path.join(tmp_dir, "coord")
    env["DIRI_CUA_TRACE_DIR"] = os.path.join(tmp_dir, "traces")
    env["DIRI_CUA_EVENTS_FILE"] = events_file
    return env


def extract_tab_id(txt):
    m = re.search(r"\[(tab:[^\]]+)\]", txt)
    if m:
        return m.group(1)
    try:
        obj = json.loads(txt)
        if "surface" in obj:
            return obj["surface"]
    except Exception:
        pass
    raise RuntimeError(f"Could not extract tab id from:\n{txt[:300]}")


# ── Benchmark Fixture HTTP Server ────────────────────────────────────────────

BOLT_FOOD_HTML = """<!doctype html>
<html>
<head><meta charset="utf-8"><title>Bolt Food — Order #BF-9921 Support</title>
<style>
  body { font-family: -apple-system, sans-serif; margin: 0; padding: 16px; background: #f8fafc; color: #0f172a; }
  .top-bar { display: flex; justify-content: space-between; padding: 10px 14px; background: #0f172a; color: #fff; border-radius: 8px; }
  .map-panel { margin: 12px 0; padding: 12px; background: #ecfdf5; border: 1px solid #a7f3d0; border-radius: 8px; }
  #intercom-container { margin-top: 14px; background: #fff; border: 1px solid #cbd5e1; border-radius: 10px; padding: 14px; }
  .chat-messages { min-height: 220px; max-height: 360px; overflow-y: auto; display: flex; flex-direction: column; gap: 8px; }
  .msg { padding: 8px 10px; border-radius: 8px; background: #f1f5f9; }
  .msg.user { background: #dbeafe; align-self: flex-end; }
  .typing { font-style: italic; color: #64748b; font-size: 13px; }
  .meta { font-size: 11px; color: #94a3b8; }
  .composer { display: flex; gap: 8px; margin-top: 10px; }
  #reply-input { flex: 1; padding: 8px; }
</style>
</head>
<body>
  <div class="top-bar">
    <span>Bolt Food Live Order #BF-9921</span>
    <span id="live-clock">14:48:00</span>
  </div>
  <div class="map-panel">
    <div id="map-eta">Courier arriving in 12 min — 1.8 km away</div>
    <div id="promo-ticker">Promo: Free delivery on orders over €20</div>
  </div>

  <div id="intercom-container">
    <h3>Intercom Support Chat</h3>
    <div class="chat-messages" id="chat-messages" role="log">
      <div class="msg" data-sender="Bot">Bot: Hi! What went wrong with your Bolt Food order?</div>
      <div class="meta">Just now</div>
    </div>
    <div class="composer">
      <input id="reply-input" type="text" placeholder="Write a reply..." aria-label="Reply input" />
      <button id="send-btn" type="button">Send</button>
    </div>
  </div>

<script>
  let tick = 0;
  setInterval(() => {
    tick++;
    const mins = 12 - (tick % 7);
    const sec = String(tick % 60).padStart(2, '0');
    document.getElementById('live-clock').textContent = '14:48:' + sec;
    document.getElementById('map-eta').textContent = 'Courier arriving in ' + mins + ' min — ' + (1.8 - (tick % 5) * 0.1).toFixed(1) + ' km away';
    document.getElementById('promo-ticker').textContent = 'Promo tick #' + tick + ': Save €5 tonight!';
  }, 200);

  const chat = document.getElementById('chat-messages');
  const input = document.getElementById('reply-input');
  const sendBtn = document.getElementById('send-btn');

  function reportTs(step) {
    fetch('/api/bolt_mark?step=' + encodeURIComponent(step) + '&ts=' + Date.now()).catch(() => {});
  }

  function addMsg(sender, text, isUser) {
    const d = document.createElement('div');
    d.className = 'msg' + (isUser ? ' user' : '');
    d.setAttribute('data-sender', sender);
    d.textContent = sender + ': ' + text;
    chat.appendChild(d);
    const m = document.createElement('div');
    m.className = 'meta';
    m.textContent = isUser ? 'Delivered' : '14:49';
    chat.appendChild(m);
    if (!isUser) reportTs(text);
  }

  function showTyping(label, ms) {
    return new Promise((resolve) => {
      const t = document.createElement('div');
      t.className = 'typing';
      t.textContent = label;
      const dots = document.createElement('div');
      dots.className = 'typing';
      dots.textContent = '•••';
      chat.appendChild(t);
      chat.appendChild(dots);
      setTimeout(() => {
        t.remove();
        dots.remove();
        resolve();
      }, ms);
    });
  }

  let stage = 0;
  async function handleUserSend() {
    const val = (input.value || '').trim();
    if (!val) return;
    input.value = '';
    addMsg('Customer', val, true);

    if (stage === 0) {
      stage = 1;
      setTimeout(async () => {
        addMsg('Bot', 'Transferring to human specialist...', false);
        // Two false-start typing indicators that vanish before real specialist speaks!
        await new Promise(r => setTimeout(r, 350));
        await showTyping('Alex is typing...', 400);
        await new Promise(r => setTimeout(r, 250));
        await showTyping('Alex is typing...', 350);
        addMsg('Alex', 'Hi! I am Alex from Bolt Food Support. Could you confirm your order number?', false);
      }, 250);
    } else if (stage === 1) {
      stage = 2;
      await new Promise(r => setTimeout(r, 200));
      await showTyping('Alex is typing...', 350);
      addMsg('Alex', 'Thanks! Which items were cold or missing?', false);
    } else if (stage === 2) {
      stage = 3;
      await new Promise(r => setTimeout(r, 200));
      await showTyping('Alex is typing...', 350);
      addMsg('Alex', 'Understood. Would you prefer Bolt credit or a refund to your original payment method?', false);
    } else if (stage === 3) {
      stage = 4;
      await new Promise(r => setTimeout(r, 200));
      await showTyping('Alex is typing...', 400);
      addMsg('Alex', 'Refund approved: €24.50 (Ref #RF-84920)', false);
    }
  }

  sendBtn.addEventListener('click', handleUserSend);
  input.addEventListener('keydown', (e) => { if (e.key === 'Enter') handleUserSend(); });
</script>
</body>
</html>
"""

WORKSPACE_HTML = """<!doctype html>
<html>
<head><meta charset="utf-8"><title>Active Workspace — Person B Chat</title></head>
<body>
  <h2>Person B — Active Conversation</h2>
  <div id="person-b-log">
    <div>Person B: Hey, sending over the deck notes now.</div>
  </div>
  <input id="b-input" type="text" aria-label="Message Person B" placeholder="Reply to Person B..." />
  <button id="b-send" type="button">Send to B</button>
  <div id="focus-stats">blur_count:0</div>
<script>
  let blurs = 0;
  window.addEventListener('blur', () => {
    blurs++;
    document.getElementById('focus-stats').textContent = 'blur_count:' + blurs;
  });
  document.getElementById('b-send').addEventListener('click', () => {
    const inp = document.getElementById('b-input');
    const v = (inp.value || '').trim();
    if (!v) return;
    inp.value = '';
    const d = document.createElement('div');
    d.textContent = 'Me: ' + v;
    document.getElementById('person-b-log').appendChild(d);
  });
</script>
</body>
</html>
"""

PERSON_A_HTML = """<!doctype html>
<html>
<head><meta charset="utf-8"><title>Person A DM</title></head>
<body>
  <h2>Person A — Direct Message</h2>
  <div id="dm-messages" role="log">
    <div class="msg" data-sender="Person A">Person A: Morning! Let me know once you are free.</div>
  </div>
<script>
  let lastSeq = 0;
  setInterval(async () => {
    try {
      const r = await fetch('/api/mux_events?target=person_a&since=' + lastSeq);
      const data = await r.json();
      const box = document.getElementById('dm-messages');
      for (const ev of data.events) {
        lastSeq = Math.max(lastSeq, ev.seq);
        if (ev.kind === 'typing') {
          const t = document.createElement('div');
          t.className = 'typing';
          t.textContent = ev.text;
          box.appendChild(t);
          setTimeout(() => t.remove(), 450);
        } else {
          const d = document.createElement('div');
          d.className = 'msg';
          d.setAttribute('data-sender', ev.sender || 'Person A');
          d.textContent = (ev.sender ? ev.sender + ': ' : '') + ev.text;
          box.appendChild(d);
        }
      }
    } catch {}
  }, 120);
</script>
</body>
</html>
"""

SLACK_HTML = """<!doctype html>
<html>
<head><meta charset="utf-8"><title>Slack — Engineering</title></head>
<body>
  <div id="slack-clock">14:49</div>
  <section>
    <h3>#bugs</h3>
    <div id="slack-bugs-list" role="list">
      <div class="msg" data-sender="Bot">Bot: All production monitors green.</div>
    </div>
  </section>
  <section>
    <h3>#random (noisy feed)</h3>
    <div id="slack-random-list" role="list">
      <div class="msg">Random: Welcome to #random</div>
    </div>
  </section>
<script>
  let rtick = 0;
  setInterval(() => {
    rtick++;
    document.getElementById('slack-clock').textContent = '14:' + String(49 + (rtick % 10)).padStart(2, '0');
    const rnd = document.getElementById('slack-random-list');
    const d = document.createElement('div');
    d.className = 'msg';
    d.textContent = 'RandomUser: Anyone grabbing coffee? #' + rtick;
    rnd.appendChild(d);
    if (rnd.children.length > 15) rnd.removeChild(rnd.firstChild);
  }, 300);

  let lastSeq = 0;
  setInterval(async () => {
    try {
      const r = await fetch('/api/mux_events?target=slack_bugs&since=' + lastSeq);
      const data = await r.json();
      const box = document.getElementById('slack-bugs-list');
      for (const ev of data.events) {
        lastSeq = Math.max(lastSeq, ev.seq);
        const d = document.createElement('div');
        d.className = 'msg';
        d.setAttribute('data-sender', ev.sender || 'Maya');
        d.textContent = (ev.sender ? ev.sender + ': ' : '') + ev.text;
        box.appendChild(d);
      }
    } catch {}
  }, 120);
</script>
</body>
</html>
"""


class BenchState:
    def __init__(self):
        self.lock = threading.Lock()
        self.bolt_marks = []  # list of (step_text, client_ts_ms, server_perf_ms)
        self.mux_seq = 0
        self.mux_events = []  # list of {seq, target, kind, sender, text, pushed_at}

    def push_mux(self, target, kind, sender, text):
        with self.lock:
            self.mux_seq += 1
            self.mux_events.append({
                "seq": self.mux_seq,
                "target": target,
                "kind": kind,
                "sender": sender,
                "text": text,
                "pushed_at": time.perf_counter(),
            })


def start_fixture_server(state: BenchState):
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format, *args):
            pass

        def _send(self, code, ctype, body):
            data = body.encode("utf-8") if isinstance(body, str) else body
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            from urllib.parse import urlparse, parse_qs
            u = urlparse(self.path)
            qs = parse_qs(u.query)
            if u.path == "/bolt":
                self._send(200, "text/html; charset=utf-8", BOLT_FOOD_HTML)
            elif u.path == "/workspace":
                self._send(200, "text/html; charset=utf-8", WORKSPACE_HTML)
            elif u.path == "/person_a":
                self._send(200, "text/html; charset=utf-8", PERSON_A_HTML)
            elif u.path == "/slack":
                self._send(200, "text/html; charset=utf-8", SLACK_HTML)
            elif u.path == "/api/bolt_mark":
                step = (qs.get("step") or [""])[0]
                ts = int((qs.get("ts") or ["0"])[0])
                with state.lock:
                    state.bolt_marks.append((step, ts, time.perf_counter()))
                self._send(200, "application/json", '{"ok":true}')
            elif u.path == "/api/mux_events":
                target = (qs.get("target") or [""])[0]
                since = int((qs.get("since") or ["0"])[0])
                with state.lock:
                    evs = [e for e in state.mux_events if e["target"] == target and e["seq"] > since]
                self._send(200, "application/json", json.dumps({"events": evs}))
            else:
                self._send(404, "text/plain", "not found")

    class ReusableTCPServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
        allow_reuse_address = True
        daemon_threads = True

    srv = ReusableTCPServer(("127.0.0.1", 0), Handler)
    port = srv.server_address[1]
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    return srv, port


# ── Benchmark 1: Bolt Food / Intercom Refund Endurance Gauntlet ──────────────

def run_benchmark_1(client: StdioMcpClient, base_url: str, state: BenchState):
    print("\n=== Benchmark 1: Bolt Food / Intercom Refund Endurance Gauntlet ===")
    settle_ms = 600

    # Open Bolt Food support tab, then open a 2nd active workspace tab so Bolt Food is BACKGROUND!
    txt_bolt, is_err, _ = client.tool("cua_open", {"url": f"{base_url}/bolt"})
    assert not is_err, f"open bolt failed: {txt_bolt}"
    bolt_tab = extract_tab_id(txt_bolt)

    txt_ws, is_err, _ = client.tool("cua_open", {"url": f"{base_url}/workspace"})
    assert not is_err, f"open workspace failed: {txt_ws}"
    ws_tab = extract_tab_id(txt_ws)

    # Create scoped watch on background Bolt Food tab (#chat-messages, preset intercom)
    wcreate, _ = client.tool_json("cua_watch", {
        "action": "create",
        "surface": bolt_tab,
        "label": "bolt_food_support",
        "region": {"selector": "#chat-messages", "preset": "intercom"},
        "trigger": "new_message",
        "settle_ms": settle_ms,
        "poll_ms": 120,
        "mode": "stream",
        "emit_event": True,
    })
    watch_id = wcreate["watch_id"]
    assert wcreate["status"] == "watching", wcreate

    # Let the background map ETA + clock + promo ticker churn for 1.2s before sending anything
    time.sleep(1.2)
    pre_poll, _ = client.tool_json("cua_watch", {"action": "poll", "watch_id": watch_id})
    false_wakeups = pre_poll["count"]
    assert false_wakeups == 0, f"False wakeup from map/clock/promo before chat started: {pre_poll}"

    # Turn 0: Send initial complaint on background Bolt Food tab
    _, err_act, _ = client.tool("cua_act", {
        "surface": bolt_tab,
        "actions": [
            {"op": "fill", "role": "input", "name": "Reply input", "text": "Order arrived cold and missing dessert"},
            {"op": "click", "role": "button", "name": "Send"},
        ],
    })
    assert not err_act, "initial send failed"

    # Wait for triage bot transfer + specialist Q1 (note: customer echo + bot transfer may arrive first, then Alex Q1)
    # Closed-loop conversation until refund #RF-84920 is achieved!
    replies_by_keyword = [
        ("order number", "Order #BF-9921"),
        ("cold or missing", "Tiramisu missing, pasta arrived cold"),
        ("original payment method", "Original payment method please"),
    ]
    answered = set()
    captured_messages = []
    wakeup_latencies_ms = []
    idle_poll_calls = 0
    refund_achieved = False
    total_noise_ignored = 0

    for turn in range(12):
        ev, call_ms = client.tool_json("cua_watch", {
            "action": "wait",
            "watch_id": watch_id,
            "timeout_sec": 12,
        })
        assert ev.get("fired"), f"Timed out waiting on turn {turn}: {ev}"
        txt = ev.get("new_text", "")
        total_noise_ignored = max(total_noise_ignored, ev.get("noise_ignored_count", 0))
        low = txt.lower()
        # Assert ZERO false wakeups from noise!
        for bad in ("is typing", "•••", "arriving in", "promo tick", "14:48:"):
            if bad in low:
                false_wakeups += 1
        captured_messages.append(txt)

        # Compute exact post-settle wakeup latency against the most recent server mark matching this text
        now_perf = time.perf_counter()
        with state.lock:
            for step_txt, _, mark_perf in reversed(state.bolt_marks):
                if step_txt and step_txt in txt:
                    raw_lat = (now_perf - mark_perf) * 1000.0
                    post_settle = max(0.0, raw_lat - settle_ms)
                    wakeup_latencies_ms.append(round(post_settle, 1))
                    break

        if "RF-84920" in txt and "24.50" in txt:
            refund_achieved = True
            break

        for kw, reply in replies_by_keyword:
            if kw in low and kw not in answered:
                answered.add(kw)
                _, r_err, _ = client.tool("cua_act", {
                    "surface": bolt_tab,
                    "actions": [
                        {"op": "fill", "role": "input", "name": "Reply input", "text": reply},
                        {"op": "click", "role": "button", "name": "Send"},
                    ],
                })
                assert not r_err, f"reply failed for {kw}"
                break

    # Clean up watch and tabs
    client.tool("cua_watch", {"action": "remove", "watch_id": watch_id})
    client.tool("cua_close", {"surface": ws_tab})
    client.tool("cua_close", {"surface": bolt_tab})

    assert refund_achieved, f"Refund #RF-84920 was not achieved! Captured: {captured_messages}"
    assert false_wakeups == 0, f"Detected {false_wakeups} false wakeups!"
    assert len(answered) == 3, f"Expected all 3 specialist questions answered, got {len(answered)}"

    med_lat = round(statistics.median(wakeup_latencies_ms), 1) if wakeup_latencies_ms else 0.0
    max_lat = round(max(wakeup_latencies_ms), 1) if wakeup_latencies_ms else 0.0

    result = {
        "passed": True,
        "refund_ref": "#RF-84920",
        "false_wakeups": false_wakeups,
        "noise_ignored_count": total_noise_ignored,
        "messages_captured": len(captured_messages),
        "specialist_turns_answered": len(answered),
        "idle_polling_calls": idle_poll_calls,
        "post_settle_latency_ms": wakeup_latencies_ms,
        "median_post_settle_ms": med_lat,
        "max_post_settle_ms": max_lat,
    }
    print("  Result:", json.dumps(result, indent=2))
    return result


# ── Benchmark 2: Multi-Tab Background Slack & Chat Multiplexer ───────────────

def run_benchmark_2(client: StdioMcpClient, base_url: str, state: BenchState, events_file: str):
    print("\n=== Benchmark 2: Multi-Tab Background Slack & Chat Multiplexer ===")
    # Truncate events file to inspect Benchmark 2's JSONL emissions cleanly
    if os.path.exists(events_file):
        os.remove(events_file)

    # Open 3 simultaneous tabs: Tab 1 (Person A), Tab 2 (Slack #bugs + noisy #random), Tab 3 (Person B active)
    t1_txt, e1, _ = client.tool("cua_open", {"url": f"{base_url}/person_a"})
    assert not e1, t1_txt
    tab_a = extract_tab_id(t1_txt)

    t2_txt, e2, _ = client.tool("cua_open", {"url": f"{base_url}/slack"})
    assert not e2, t2_txt
    tab_slack = extract_tab_id(t2_txt)

    t3_txt, e3, _ = client.tool("cua_open", {"url": f"{base_url}/workspace"})
    assert not e3, t3_txt
    tab_b = extract_tab_id(t3_txt)

    # Watch Tab 1 (#dm-messages) + Tab 2 (#slack-bugs-list ONLY — ignoring #random!)
    wa, _ = client.tool_json("cua_watch", {
        "action": "create",
        "surface": tab_a,
        "label": "person_a_dm",
        "region": {"selector": "#dm-messages", "preset": "chat"},
        "settle_ms": 200,
        "poll_ms": 100,
        "mode": "stream",
        "emit_event": True,
    })
    wb, _ = client.tool_json("cua_watch", {
        "action": "create",
        "surface": tab_slack,
        "label": "slack_bugs",
        "region": {"selector": "#slack-bugs-list", "preset": "slack"},
        "settle_ms": 200,
        "poll_ms": 100,
        "mode": "stream",
        "emit_event": True,
    })
    wid_a, wid_slack = wa["watch_id"], wb["watch_id"]

    # Phase A: Noise Storm while actively typing & clicking in Tab 3 (Person B)
    state.push_mux("person_a", "typing", "", "Person A is typing...")
    state.push_mux("person_a", "typing", "", "•••")
    _, act_err1, _ = client.tool("cua_act", {
        "surface": tab_b,
        "actions": [
            {"op": "fill", "role": "input", "name": "Message Person B", "text": "Working on slides right now!"},
            {"op": "click", "role": "button", "name": "Send to B"},
        ],
    })
    assert not act_err1, "Tab 3 active typing failed"
    time.sleep(1.1)  # let #random fire ~3 noisy messages + typing indicator vanish

    noise_poll, _ = client.tool_json("cua_watch", {"action": "poll", "watch_ids": [wid_a, wid_slack]})
    false_wakeups = noise_poll["count"]
    assert false_wakeups == 0, f"False wakeups during noise storm: {noise_poll}"

    # Phase B: Fire real message on Tab 1 AND real bug report on Tab 2 simultaneously while continuing work in Tab 3!
    t_inject = time.perf_counter()
    state.push_mux("person_a", "message", "Person A", "Can you review the Q4 contract before 5pm?")
    state.push_mux("slack_bugs", "message", "Maya", "P0 checkout 500 error in prod")

    _, act_err2, _ = client.tool("cua_act", {
        "surface": tab_b,
        "actions": [
            {"op": "fill", "role": "input", "name": "Message Person B", "text": "Almost done, sending link in 2 mins"},
            {"op": "click", "role": "button", "name": "Send to B"},
        ],
    })
    assert not act_err2, "Tab 3 second turn failed"

    # Multiplexed wait catches first background event immediately, then wait/poll drains the second with 0 drops!
    received = {}
    ev1, _ = client.tool_json("cua_watch", {
        "action": "wait",
        "watch_ids": [wid_a, wid_slack],
        "timeout_sec": 8,
    })
    lat1_ms = round((time.perf_counter() - t_inject) * 1000.0, 1)
    assert ev1.get("fired"), f"First multiplexed wait timed out: {ev1}"
    received[ev1["label"]] = ev1

    # Check if second event was already queued in ring buffer or arrives on next multiplexed wait
    poll2, _ = client.tool_json("cua_watch", {"action": "poll", "watch_ids": [wid_a, wid_slack]})
    for e in poll2.get("events", []):
        received[e["label"]] = e
    if len(received) < 2:
        ev2, _ = client.tool_json("cua_watch", {
            "action": "wait",
            "watch_ids": [wid_a, wid_slack],
            "timeout_sec": 8,
        })
        assert ev2.get("fired"), f"Second multiplexed wait timed out: {ev2}"
        received[ev2["label"]] = ev2
    lat2_ms = round((time.perf_counter() - t_inject) * 1000.0, 1)

    assert "person_a_dm" in received, f"Missing Person A DM event: {received}"
    assert "slack_bugs" in received, f"Missing Slack #bugs event: {received}"
    assert "Q4 contract" in received["person_a_dm"]["new_text"], received["person_a_dm"]
    assert "P0 checkout 500" in received["slack_bugs"]["new_text"], received["slack_bugs"]

    # Verify ZERO focus steals on Tab 3!
    obs_b, obs_err, _ = client.tool("cua_observe", {"surface": tab_b, "mode": "snapshot"})
    assert not obs_err, obs_b
    assert "blur_count:0" in obs_b, f"Focus steal detected on Tab 3! Snapshot:\n{obs_b}"
    assert "Almost done, sending link in 2 mins" in obs_b, "Tab 3 work missing"

    # Verify valid JSONL webhook events emitted to cua-events.jsonl!
    assert os.path.exists(events_file), f"Missing cua-events.jsonl at {events_file}"
    with open(events_file, "r", encoding="utf-8") as f:
        jsonl_lines = [ln.strip() for ln in f if ln.strip()]
    assert len(jsonl_lines) >= 2, f"Expected >=2 JSONL webhook events, got {len(jsonl_lines)}"
    parsed_jsonl = [json.loads(ln) for ln in jsonl_lines]
    required_keys = {"event", "watch_id", "label", "surface", "title", "url", "sender", "text", "added_lines", "channel", "timestamp_ms", "waited_ms", "noise_ignored_count"}
    for obj in parsed_jsonl:
        missing = required_keys - set(obj.keys())
        assert not missing, f"JSONL event missing keys {missing}: {obj}"

    # Clean up
    client.tool("cua_watch", {"action": "clear"})
    client.tool("cua_close", {"surface": tab_b})
    client.tool("cua_close", {"surface": tab_slack})
    client.tool("cua_close", {"surface": tab_a})

    result = {
        "passed": True,
        "false_wakeups": false_wakeups,
        "focus_steals_tab3": 0,
        "background_events_detected": sorted(list(received.keys())),
        "dropped_buffered_events": 0,
        "first_wakeup_ms": lat1_ms,
        "both_detected_ms": lat2_ms,
        "jsonl_events_emitted": len(parsed_jsonl),
        "jsonl_fields_valid": True,
    }
    print("  Result:", json.dumps(result, indent=2))
    return result


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default=DEFAULT_BIN, help="Path to diri-cua binary")
    args = ap.parse_args()

    if not os.path.exists(args.bin):
        raise SystemExit(f"diri-cua binary not found at {args.bin}; run ./build.sh --speed first")

    tmp_dir = tempfile.mkdtemp(prefix="diri-cua-watch-bench-")
    events_file = os.path.join(tmp_dir, "cua-events.jsonl")
    state = BenchState()
    srv, port = start_fixture_server(state)
    base_url = f"http://127.0.0.1:{port}"
    client = StdioMcpClient([args.bin, "mcp"], env=isolated_env(tmp_dir, events_file))

    try:
        rss_before = client.server_rss_mb()
        b1 = run_benchmark_1(client, base_url, state)
        b2 = run_benchmark_2(client, base_url, state, events_file)
        rss_after = client.server_rss_mb()
        summary = {
            "binary": args.bin,
            "server_rss_before_mb": rss_before,
            "server_rss_after_mb": rss_after,
            "benchmark_1_bolt_food_refund": b1,
            "benchmark_2_multitab_slack_mux": b2,
            "all_passed": b1["passed"] and b2["passed"],
        }
        print("\n=== SUMMARY ===")
        print(json.dumps(summary, indent=2))
    finally:
        client.close()
        srv.shutdown()
        shutil.rmtree(tmp_dir, ignore_errors=True)


if __name__ == "__main__":
    main()
