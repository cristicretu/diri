#!/usr/bin/env python3
"""
Gauntlet 1: Execution-graded 10-turn Chat & Thread Relay Benchmark (Slack/Discord torture app).

Exercises:
  1. Multi-line `fill` with `\n` + `submit: true` on Enter-to-send `contenteditable` composers
     (must insert Shift+Enter soft newlines and send ONE message, zero accidental split sends!).
  2. CSS `:hover` hidden message action bars (`display: none` until `.msg-row:hover`) — BOTH
     single-batch `[hover(by text), click]` AND 2-turn `hover -> snapshot -> click @ref`!
  3. Slide-out Thread Reply drawer + multi-turn thread conversation.
  4. Portaled `@mention` autocomplete `[role="listbox"]` surfaced at top of snapshot.
  5. Multi-channel switching (`#engineering`, `#releases`, `#incidents`) with 80+ messages.
  6. Zero-dialog inline PNG image paste (`op:"upload"` targeting `contenteditable`, no `<input type="file">`).
"""

import argparse
import http.server
import json
import os
import pathlib
import re
import struct
import subprocess
import tempfile
import threading
import time
import zlib

APP_HTML = r"""<!doctype html>
<html>
<head>
<meta charset="utf-8">
<title>RelayChat — Multi-Channel & Thread Workspace</title>
<style>
  * { box-sizing: border-box; font-family: -apple-system, BlinkMacSystemFont, sans-serif; }
  body { margin: 0; display: flex; height: 100vh; background: #111214; color: #eceef2; overflow: hidden; }
  #sidebar { width: 200px; background: #18191d; border-right: 1px solid #272930; padding: 12px; display: flex; flex-direction: column; gap: 6px; }
  #sidebar button { text-align: left; background: transparent; color: #b5bac1; border: 0; padding: 6px 10px; border-radius: 6px; cursor: pointer; font-size: 14px; }
  #sidebar button.active, #sidebar button:hover { background: #2b2d31; color: #fff; }
  #main { flex: 1; display: flex; flex-direction: column; min-width: 0; }
  #header { padding: 12px 16px; border-bottom: 1px solid #272930; font-weight: 600; display: flex; justify-content: space-between; }
  #timeline { flex: 1; overflow-y: auto; padding: 12px 16px; }
  .msg-row { position: relative; padding: 8px 10px; border-radius: 6px; margin-bottom: 4px; }
  .msg-row:hover { background: #1e2024; }
  .msg-author { font-weight: 600; color: #fff; margin-right: 8px; }
  .msg-text { white-space: pre-wrap; margin-top: 2px; color: #dbdee1; }
  .msg-reactions { margin-top: 4px; display: flex; gap: 6px; font-size: 12px; }
  .rx-pill { background: #2b2d31; border-radius: 10px; padding: 2px 7px; }
  .msg-actions { display: none; position: absolute; right: 10px; top: 4px; background: #2b2d31; border: 1px solid #3f4147; border-radius: 6px; padding: 2px; gap: 4px; }
  .msg-row:hover .msg-actions { display: flex; }
  .msg-actions button { background: transparent; border: 0; color: #dbdee1; padding: 4px 8px; cursor: pointer; font-size: 12px; border-radius: 4px; }
  .msg-actions button:hover { background: #3f4147; color: #fff; }
  #composer-wrap { padding: 12px 16px; border-top: 1px solid #272930; }
  .composer { min-height: 44px; max-height: 140px; overflow-y: auto; background: #23252a; border: 1px solid #35373e; border-radius: 8px; padding: 10px 12px; color: #fff; outline: none; white-space: pre-wrap; }
  #thread-drawer { width: 340px; background: #18191d; border-left: 1px solid #272930; display: none; flex-direction: column; }
  #thread-drawer.open { display: flex; }
  #thread-head { padding: 12px 14px; border-bottom: 1px solid #272930; display: flex; justify-content: space-between; align-items: center; font-weight: 600; }
  #thread-msgs { flex: 1; overflow-y: auto; padding: 10px 14px; }
  #thread-comp-wrap { padding: 10px 14px; border-top: 1px solid #272930; }
  #mention-portal { display: none; position: fixed; left: 220px; bottom: 72px; width: 220px; background: #23252a; border: 1px solid #3f4147; border-radius: 8px; padding: 4px; z-index: 9999; box-shadow: 0 8px 24px rgba(0,0,0,0.45); }
  #mention-portal.open { display: block; }
  #mention-portal [role="option"] { padding: 6px 10px; border-radius: 5px; cursor: pointer; font-size: 13px; }
  #mention-portal [role="option"]:hover { background: #35373e; }
  #metrics { font-size: 11px; color: #949ba4; }
</style>
</head>
<body>
  <nav id="sidebar" aria-label="Channels">
    <div style="font-size:12px;color:#949ba4;padding:4px 8px;">CHANNELS</div>
    <button data-ch="engineering" class="active"># engineering</button>
    <button data-ch="releases"># releases</button>
    <button data-ch="incidents"># incidents</button>
  </nav>
  <main id="main">
    <div id="header">
      <span id="ch-title"># engineering</span>
      <span id="metrics">sent=0 split_errors=0 reactions=0 threads=0 uploads=0</span>
    </div>
    <div id="timeline" role="feed" aria-label="Messages"></div>
    <div id="composer-wrap">
      <div id="main-composer" class="composer" role="textbox" aria-label="Message #engineering" enterkeyhint="send" contenteditable="true"></div>
    </div>
  </main>
  <aside id="thread-drawer" role="dialog" aria-label="Thread">
    <div id="thread-head">
      <span id="thread-title">Thread</span>
      <button id="close-thread" aria-label="Close thread">Close</button>
    </div>
    <div id="thread-msgs"></div>
    <div id="thread-comp-wrap">
      <div id="thread-composer" class="composer" role="textbox" aria-label="Reply in thread" enterkeyhint="send" contenteditable="true"></div>
    </div>
  </aside>
  <div id="mention-portal" role="listbox" aria-label="Mention suggestions">
    <div role="option" data-mention="@alice">@alice — Release Lead</div>
    <div role="option" data-mention="@bob">@bob — Infra SRE</div>
    <div role="option" data-mention="@carol">@carol — Design Eng</div>
  </div>
<script>
const STATE = {
  channel: 'engineering',
  activeThreadId: null,
  nextId: 100,
  stats: { sent: 0, split_errors: 0, reactions: 0, threads: 0, uploads: 0, edits: 0 },
  channels: {
    engineering: [],
    releases: [
      { id: 10, author: 'alice', text: 'Release v2.0.2 cut is green — ready for smoke checks', reactions: [], replies: [] },
      { id: 11, author: 'bob', text: 'Artifact manifest verified on darwin-arm64 and linux-x86_64', reactions: [], replies: [] },
    ],
    incidents: [
      { id: 20, author: 'bob', text: 'INC-402: Elevated webhook latency in eu-central-1', reactions: [], replies: [] },
    ],
  },
};
// Pre-populate 45 older messages in #engineering to exercise scrollable message timelines!
for (let i = 1; i <= 45; i++) {
  STATE.channels.engineering.push({ id: i, author: i % 2 ? 'alice' : 'bob', text: `History message #${i}: routine CI build log`, reactions: [], replies: [] });
}
STATE.channels.engineering.push({ id: 46, author: 'alice', text: 'Deploy v2.0.2 passed all 60 unit tests', reactions: [], replies: [] });

function renderStats() {
  const s = STATE.stats;
  document.getElementById('metrics').textContent = `sent=${s.sent} split_errors=${s.split_errors} reactions=${s.reactions} threads=${s.threads} uploads=${s.uploads} edits=${s.edits}`;
}

function renderTimeline() {
  const tl = document.getElementById('timeline');
  tl.innerHTML = '';
  for (const m of STATE.channels[STATE.channel]) {
    const row = document.createElement('div');
    row.className = 'msg-row';
    row.setAttribute('role', 'listitem');
    row.setAttribute('data-message-id', String(m.id));
    row.innerHTML = `
      <div><span class="msg-author">${m.author}</span><span style="font-size:11px;color:#949ba4">#${m.id}</span></div>
      <div class="msg-text"></div>
      <div class="msg-reactions"></div>
      <div class="msg-actions">
        <button class="act-react" aria-label="Add reaction">React +1</button>
        <button class="act-thread" aria-label="Reply in thread">Reply in thread</button>
        <button class="act-edit" aria-label="Edit message">Edit</button>
      </div>
    `;
    row.querySelector('.msg-text').textContent = m.text;
    const rxEl = row.querySelector('.msg-reactions');
    for (const r of m.reactions) {
      const sp = document.createElement('span');
      sp.className = 'rx-pill';
      sp.textContent = r;
      rxEl.appendChild(sp);
    }
    if (m.replies.length > 0) {
      const thBtn = document.createElement('button');
      thBtn.textContent = `${m.replies.length} replies`;
      thBtn.style.cssText = 'background:transparent;border:0;color:#5865f2;cursor:pointer;font-size:12px;padding:2px 0;';
      thBtn.onclick = () => openThread(m.id);
      rxEl.appendChild(thBtn);
    }
    row.querySelector('.act-react').onclick = () => {
      m.reactions.push('thumbsup');
      STATE.stats.reactions++;
      renderTimeline();
      renderStats();
    };
    row.querySelector('.act-thread').onclick = () => openThread(m.id);
    row.querySelector('.act-edit').onclick = () => {
      m.text = m.text + ' [edited]';
      STATE.stats.edits++;
      renderTimeline();
      renderStats();
    };
    tl.appendChild(row);
  }
  tl.scrollTop = tl.scrollHeight;
  renderStats();
}

function findMsg(id) {
  for (const ch of Object.keys(STATE.channels)) {
    const m = STATE.channels[ch].find((x) => x.id === id);
    if (m) return m;
  }
  return null;
}

function openThread(id) {
  STATE.activeThreadId = id;
  const drawer = document.getElementById('thread-drawer');
  drawer.classList.add('open');
  renderThread();
}

function renderThread() {
  const m = findMsg(STATE.activeThreadId);
  const box = document.getElementById('thread-msgs');
  box.innerHTML = '';
  if (!m) return;
  document.getElementById('thread-title').textContent = `Thread #${m.id}`;
  const root = document.createElement('div');
  root.style.cssText = 'padding:8px;border-bottom:1px solid #272930;margin-bottom:8px;white-space:pre-wrap;';
  root.textContent = `${m.author}: ${m.text}`;
  box.appendChild(root);
  for (const r of m.replies) {
    const d = document.createElement('div');
    d.style.cssText = 'padding:6px 8px;background:#23252a;border-radius:6px;margin-bottom:6px;white-space:pre-wrap;';
    d.textContent = `${r.author}: ${r.text}`;
    box.appendChild(d);
  }
}

document.getElementById('close-thread').onclick = () => {
  STATE.activeThreadId = null;
  document.getElementById('thread-drawer').classList.remove('open');
};

document.querySelectorAll('#sidebar button[data-ch]').forEach((btn) => {
  btn.onclick = () => {
    STATE.channel = btn.dataset.ch;
    document.querySelectorAll('#sidebar button[data-ch]').forEach((b) => b.classList.toggle('active', b === btn));
    document.getElementById('ch-title').textContent = '# ' + STATE.channel;
    document.getElementById('main-composer').setAttribute('aria-label', 'Message #' + STATE.channel);
    renderTimeline();
  };
});

function wireComposer(el, onSend) {
  el.addEventListener('keydown', (ev) => {
    if (ev.key === 'Enter' && !ev.shiftKey) {
      ev.preventDefault();
      const raw = (el.innerText || '').replace(/\r/g, '').trim();
      if (!raw) return;
      // Detect accidental split send if message starts with "PART2:" without "PART1:"!
      if (raw.includes('PART2:') && !raw.includes('PART1:')) STATE.stats.split_errors++;
      el.innerHTML = '';
      document.getElementById('mention-portal').classList.remove('open');
      onSend(raw);
    }
  });
  el.addEventListener('input', () => {
    const raw = (el.innerText || '');
    const portal = document.getElementById('mention-portal');
    if (/(^|\s)@[a-z]*$/i.test(raw)) portal.classList.add('open');
    else portal.classList.remove('open');
  });
  el.addEventListener('paste', (ev) => {
    const files = ev.clipboardData && ev.clipboardData.files;
    if (files && files.length) {
      ev.preventDefault();
      STATE.stats.uploads++;
      const f = files[0];
      el.appendChild(document.createTextNode(` [attached:${f.name}:${f.size}B]`));
      renderStats();
    }
  });
}

document.querySelectorAll('#mention-portal [role="option"]').forEach((opt) => {
  opt.onclick = () => {
    const comp = document.getElementById('main-composer');
    const cur = (comp.innerText || '').replace(/@[a-z]*$/i, opt.dataset.mention + ' ');
    comp.textContent = cur;
    document.getElementById('mention-portal').classList.remove('open');
    comp.focus();
  };
});

wireComposer(document.getElementById('main-composer'), (text) => {
  const id = STATE.nextId++;
  STATE.channels[STATE.channel].push({ id, author: 'me', text, reactions: [], replies: [] });
  STATE.stats.sent++;
  renderTimeline();
});

wireComposer(document.getElementById('thread-composer'), (text) => {
  const m = findMsg(STATE.activeThreadId);
  if (!m) return;
  m.replies.push({ author: 'me', text });
  STATE.stats.threads++;
  renderThread();
  renderTimeline();
});

window.__chatState = () => JSON.stringify(STATE);
renderTimeline();
</script>
</body>
</html>
"""


def make_test_png(path: pathlib.Path):
    w, h = 64, 48
    raw = bytearray()
    for y in range(h):
        raw.append(0)
        for x in range(w):
            raw.extend((24, 180, 120) if 8 <= x <= 56 and 8 <= y <= 40 else (24, 24, 28))
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(bytes(raw), 6)) + chunk(b"IEND", b""))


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

    tmpdir = pathlib.Path(tempfile.mkdtemp(prefix="diri-chat-gauntlet-"))
    png = tmpdir / "alert-graph.png"
    make_test_png(png)

    env = dict(os.environ)
    if headless:
        env["DIRI_CUA_EXT_DIR"] = str(tmpdir / "no-ext")
        env["DIRI_CUA_SETUP_HOME"] = str(tmpdir / "no-home")

    mcp = McpClient(bin_path, env=env)
    tab = None
    t_all = time.time()
    try:
        o, ms, err = mcp.call("cua_open", {"url": f"http://127.0.0.1:{port}/"})
        assert not err, o
        tab = o.split("]")[0].lstrip("[")

        # Turn 1: Multi-line message with \n + submit:true on Enter-to-send composer (must NOT split!)
        a1, _, _ = mcp.call("cua_act", {"surface": tab, "actions": [
            {"op": "fill", "role": "textbox", "name": "Message #engineering", "text": "PART1: Ship checklist\nPART2: Verify zero split sends\nPART3: All green", "submit": True, "trusted": True},
        ]})
        assert "split_errors=0" in a1 and "sent=1" in a1, f"Turn 1 multi-line split failed!\n{a1[:600]}"

        # Turn 2: Single-batch CSS `:hover` by message text -> click hidden `Add reaction` button!
        a2, _, _ = mcp.call("cua_act", {"surface": tab, "actions": [
            {"op": "hover", "name": "Deploy v2.0.2 passed"},
            {"op": "click", "role": "button", "name": "Add reaction"},
        ]})
        assert "reactions=1" in a2, f"Turn 2 single-batch hover+react failed!\n{a2[:600]}"

        # Turn 3 & 4: 2-turn CSS `:hover` on a DIFFERENT message -> inspect diff for hidden button -> click `Reply in thread`!
        a3, _, _ = mcp.call("cua_act", {"surface": tab, "actions": [
            {"op": "hover", "name": "PART1: Ship checklist"},
        ]})
        assert "Reply in thread" in a3, f"Turn 3 hover snapshot did not preserve CSS :hover button!\n{a3[:800]}"
        m_th = re.search(r"(@e\d+)\s+button\s+\"Reply in thread\"", a3) or re.search(r"\[Reply in thread\]\((@e\d+)\)", a3)
        assert m_th, f"Could not find Reply in thread ref in:\n{a3[:800]}"
        a4, _, _ = mcp.call("cua_act", {"surface": tab, "actions": [
            {"op": "click", "ref": m_th.group(1)},
            {"op": "fill", "role": "textbox", "name": "Reply in thread", "text": "PART1: Thread reply #1\nPART2: Multi-line inside drawer", "submit": True, "trusted": True},
            {"op": "fill", "role": "textbox", "name": "Reply in thread", "text": "Thread reply #2: confirmed!", "submit": True, "trusted": True},
            {"op": "click", "role": "button", "name": "Close thread"},
        ]})
        assert "threads=2" in a4 and "split_errors=0" in a4, f"Turn 4 thread replies failed!\n{a4[:600]}"

        # Turn 5: `@mention` autocomplete popover surfaced at top of snapshot + pick @alice + send!
        a5, _, _ = mcp.call("cua_act", {"surface": tab, "actions": [
            {"op": "fill", "role": "textbox", "name": "Message #engineering", "text": "Hey @al"},
        ]})
        assert "@alice" in a5, f"Turn 5 @mention listbox not surfaced!\n{a5[:600]}"
        a6, _, _ = mcp.call("cua_act", {"surface": tab, "actions": [
            {"op": "click", "role": "option", "name": "@alice"},
            {"op": "type", "text": "can you sign off on v2.0.2?", "submit": True},
        ]})
        assert "sent=2" in a6, f"Turn 6 mention send failed!\n{a6[:600]}"

        # Turn 7: Inline PNG paste via op:"upload" targeting contenteditable (zero <input type="file">!) + send!
        a7, _, _ = mcp.call("cua_act", {"surface": tab, "actions": [
            {"op": "fill", "role": "textbox", "name": "Message #engineering", "text": "Latency snapshot:"},
            {"op": "upload", "role": "textbox", "name": "Message #engineering", "paths": [str(png)]},
            {"op": "key", "key": "Enter"},
        ]})
        assert "uploads=1" in a7 and "sent=3" in a7 and "alert-graph.png" in a7, f"Turn 7 image upload failed!\n{a7[:600]}"

        # Turn 8: Switch to #releases channel, hover Alice's message, edit + react + post multi-line update!
        a8, _, _ = mcp.call("cua_act", {"surface": tab, "actions": [
            {"op": "click", "role": "button", "name": "# releases"},
            {"op": "hover", "name": "Release v2.0.2 cut is green"},
            {"op": "click", "role": "button", "name": "Edit message"},
            {"op": "fill", "role": "textbox", "name": "Message #releases", "text": "PART1: Smoke tests passed\nPART2: Promoting to prod", "submit": True},
        ]})
        assert "edits=1" in a8 and "sent=4" in a8 and "split_errors=0" in a8, f"Turn 8 channel switch+edit failed!\n{a8[:600]}"

        # Turn 9-10: Switch to #incidents, open thread on INC-402, post 2 multi-line incident updates + close!
        a9, _, _ = mcp.call("cua_act", {"surface": tab, "actions": [
            {"op": "click", "role": "button", "name": "# incidents"},
            {"op": "hover", "name": "INC-402"},
            {"op": "click", "role": "button", "name": "Reply in thread"},
            {"op": "fill", "role": "textbox", "name": "Reply in thread", "text": "PART1: Mitigated eu-central-1 spike\nPART2: p99 back under 40ms", "submit": True, "trusted": True},
            {"op": "fill", "role": "textbox", "name": "Reply in thread", "text": "Closing incident — postmortem linked.", "submit": True},
            {"op": "click", "role": "button", "name": "Close thread"},
        ]})
        assert "threads=4" in a9 and "split_errors=0" in a9, f"Turn 9-10 incident thread failed!\n{a9[:600]}"

        summary = {
            "gauntlet": "chat_thread_relay",
            "mode": "headless" if headless else "helium_ext",
            "passed": True,
            "wall_ms": round((time.time() - t_all) * 1000, 1),
            "mcp_calls": len(mcp.calls),
            "total_steps": sum(c["steps"] for c in mcp.calls),
            "total_bytes": sum(c["bytes"] for c in mcp.calls),
            "checks": {"sent": 4, "threads": 4, "reactions": 1, "edits": 1, "uploads": 1, "split_errors": 0},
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
