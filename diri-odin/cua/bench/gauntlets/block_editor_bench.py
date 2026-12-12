#!/usr/bin/env python3
"""
Gauntlet 3: Block Editors & Sub-Paragraph Editing Benchmark (Notion / Linear / ProseMirror / Notes).

Exercises:
  1. Multi-span `contenteditable` surgical replace via `select_text`:
     - Replaces `"Q2 roadmap"` spanning `<strong>Q2</strong> <span class="tag">roadmap</span>`
       with `"Q3 release plan"` while preserving neighboring `<a href="...">Friday launch</a>`
       and `<em>release notes</em>` spans intact!
  2. Sub-paragraph selection + rich formatting (`select_text` with empty `text` + `Cmd+B`):
     - Selects `"release notes"` inside the rich editor and applies `Cmd+B` bold formatting.
  3. Portaled slash-command menu (`/todo`, `/callout`):
     - Typing `/` opens a portaled `[role="listbox"]` menu prioritized in the snapshot.
     - Selecting `To-do list` inserts an interactive inline checkbox (`Verify macOS signing`).
  4. Inline checkbox toggling (`Verify macOS signing` -> checked).
  5. Block drag-reordering (`Block 3: Rollout Plan` dragged onto `Block 1: Executive Summary`).
  6. Plain `<textarea>` surgical sub-string replacement via `select_text`.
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
<title>BlockBench — Rich Block Editor & Sub-Paragraph Editing</title>
<style>
  * { box-sizing: border-box; font-family: -apple-system, BlinkMacSystemFont, "Inter", sans-serif; }
  body { margin: 0; background: #0f1115; color: #e5e7eb; padding: 18px; display: flex; flex-direction: column; gap: 14px; max-width: 780px; }
  h2 { margin: 0; font-size: 16px; color: #f3f4f6; }
  .card { background: #161922; border: 1px solid #2b3040; border-radius: 10px; padding: 14px; }
  #doc-body { min-height: 92px; padding: 10px 12px; border: 1px solid #30374a; border-radius: 8px; background: #10131a; line-height: 1.55; outline: none; }
  #doc-body:focus { border-color: #3b82f6; }
  #doc-body a { color: #60a5fa; }
  #doc-body .tag { background: #1e293b; color: #93c5fd; padding: 1px 5px; border-radius: 4px; }
  #slash-input { min-height: 44px; padding: 8px 12px; border: 1px solid #30374a; border-radius: 8px; background: #10131a; outline: none; margin-top: 8px; }
  #slash-input:focus { border-color: #3b82f6; }
  #slash-portal { position: fixed; top: 210px; left: 48px; width: 240px; background: #1e2230; border: 1px solid #3b4259; border-radius: 8px; padding: 4px; box-shadow: 0 10px 28px rgba(0,0,0,0.45); display: none; z-index: 999; }
  #slash-portal [role="option"] { padding: 7px 10px; border-radius: 6px; cursor: pointer; font-size: 13px; }
  #slash-portal [role="option"]:hover { background: #2d3548; }
  #inserted-blocks { display: flex; flex-direction: column; gap: 6px; margin-top: 8px; }
  .todo-row { display: flex; align-items: center; gap: 8px; background: #141925; border: 1px solid #283044; padding: 6px 10px; border-radius: 6px; }
  .callout { background: #172033; border-left: 3px solid #60a5fa; padding: 8px 12px; border-radius: 6px; font-size: 13px; }
  #block-list { display: flex; flex-direction: column; gap: 6px; margin-top: 6px; }
  .drag-block { padding: 9px 12px; background: #1a1f2c; border: 1px solid #2f3649; border-radius: 7px; cursor: grab; user-select: none; font-size: 13px; }
  .drag-block.over { border-color: #3b82f6; background: #1e293b; }
  #review-comment { width: 100%; min-height: 56px; background: #10131a; color: #e5e7eb; border: 1px solid #30374a; border-radius: 8px; padding: 8px 10px; font-size: 13px; }
  #metrics { font-family: ui-monospace, monospace; font-size: 12px; color: #9ca3af; }
</style>
</head>
<body>
  <div class="card">
    <h2>Release Brief (Rich Block Editor)</h2>
    <div id="doc-body" role="textbox" aria-multiline="true" aria-label="Document body" contenteditable="true">
      <p>Ship the <strong>Q2</strong> <span class="tag">roadmap</span> before <a id="launch-link" href="https://example.com/launch">Friday launch</a> and keep the <em>release notes</em> intact.</p>
    </div>
    <div id="slash-input" role="textbox" aria-label="New block slash prompt" contenteditable="true" data-placeholder="Type / for commands"></div>
    <div id="inserted-blocks"></div>
  </div>

  <div class="card">
    <h2>Draggable Outline Blocks</h2>
    <div id="block-list" role="list" aria-label="Outline blocks">
      <div class="drag-block" role="listitem" tabindex="0" draggable="true" data-id="b1" aria-label="Block 1: Executive Summary">Block 1: Executive Summary</div>
      <div class="drag-block" role="listitem" tabindex="0" draggable="true" data-id="b2" aria-label="Block 2: Architecture">Block 2: Architecture</div>
      <div class="drag-block" role="listitem" tabindex="0" draggable="true" data-id="b3" aria-label="Block 3: Rollout Plan">Block 3: Rollout Plan</div>
    </div>
  </div>

  <div class="card">
    <h2>Review Comment</h2>
    <textarea id="review-comment" aria-label="Review comment">Status: draft v1 — approved by infra</textarea>
  </div>

  <div id="metrics">ready</div>

  <div id="slash-portal" role="listbox" aria-label="Slash commands">
    <div role="option" tabindex="0" data-cmd="todo">To-do list</div>
    <div role="option" tabindex="0" data-cmd="code">Code block</div>
    <div role="option" tabindex="0" data-cmd="callout">Callout banner</div>
  </div>

<script>
const docBody = document.getElementById('doc-body');
const slashInput = document.getElementById('slash-input');
const slashPortal = document.getElementById('slash-portal');
const inserted = document.getElementById('inserted-blocks');
const blockList = document.getElementById('block-list');
const reviewComment = document.getElementById('review-comment');
const metrics = document.getElementById('metrics');

let slashOpened = 0, slashSelected = 0, dragMoves = 0;

function updateMetrics() {
  const txt = docBody.textContent.replace(/\s+/g, ' ').trim();
  const link = docBody.querySelector('a#launch-link');
  const linkIntact = !!(link && link.getAttribute('href') === 'https://example.com/launch' && link.textContent.includes('Friday launch'));
  const boldNodes = [...docBody.querySelectorAll('b, strong')].map(n => n.textContent.trim()).join('|');
  const boldReleaseNotes = [...docBody.querySelectorAll('b, strong')].some(n => n.textContent.includes('release notes')) ||
    [...docBody.querySelectorAll('em')].some(n => n.textContent.includes('release notes') && (n.closest('b,strong') || n.querySelector('b,strong') || parseInt(getComputedStyle(n).fontWeight, 10) >= 600));
  const todoCb = inserted.querySelector('input[type="checkbox"]');
  const todoChecked = !!(todoCb && todoCb.checked);
  const calloutPresent = !!inserted.querySelector('.callout');
  const order = [...blockList.querySelectorAll('.drag-block')].map(n => n.dataset.id).join(',');
  metrics.textContent = `link=${linkIntact} bold_notes=${boldReleaseNotes} todo=${!!todoCb} checked=${todoChecked} callout=${calloutPresent} order=${order} drag=${dragMoves}`;
  window.__benchState = {
    doc_text: txt,
    doc_html: docBody.innerHTML,
    link_intact: linkIntact,
    bold_nodes: boldNodes,
    bold_release_notes: boldReleaseNotes,
    slash_opened: slashOpened,
    slash_selected: slashSelected,
    todo_present: !!todoCb,
    todo_checked: todoChecked,
    callout_present: calloutPresent,
    block_order: order.split(','),
    drag_moves: dragMoves,
    review_comment: reviewComment.value,
  };
}

// Support Cmd+B / Ctrl+B in case a driver sends raw keydown without Blink editor command.
docBody.addEventListener('keydown', (e) => {
  if ((e.metaKey || e.ctrlKey) && !e.shiftKey && !e.altKey && e.key.toLowerCase() === 'b') {
    const sel = window.getSelection();
    if (sel && !sel.isCollapsed) {
      e.preventDefault();
      document.execCommand('bold', false, null);
      updateMetrics();
    }
  }
});
docBody.addEventListener('input', updateMetrics);
reviewComment.addEventListener('input', updateMetrics);

slashInput.addEventListener('input', () => {
  const t = slashInput.textContent.trim();
  if (t.endsWith('/') || t.startsWith('/')) {
    slashPortal.style.display = 'block';
    slashOpened++;
  } else {
    slashPortal.style.display = 'none';
  }
  updateMetrics();
});

slashPortal.querySelectorAll('[role="option"]').forEach((opt) => {
  opt.addEventListener('click', () => {
    const cmd = opt.dataset.cmd;
    slashPortal.style.display = 'none';
    slashInput.textContent = '';
    slashSelected++;
    if (cmd === 'todo') {
      const row = document.createElement('div');
      row.className = 'todo-row';
      row.innerHTML = '<input type="checkbox" aria-label="Verify macOS signing"><span>Verify macOS signing</span>';
      row.querySelector('input').addEventListener('change', updateMetrics);
      inserted.appendChild(row);
    } else if (cmd === 'callout') {
      const box = document.createElement('div');
      box.className = 'callout';
      box.textContent = 'Callout: Zero-focus background editing active.';
      inserted.appendChild(box);
    } else if (cmd === 'code') {
      const pre = document.createElement('pre');
      pre.textContent = 'cua_act(select_text="...")';
      inserted.appendChild(pre);
    }
    updateMetrics();
  });
});

let dragSrc = null;
blockList.querySelectorAll('.drag-block').forEach((blk) => {
  blk.addEventListener('dragstart', (e) => {
    dragSrc = blk;
    try { e.dataTransfer.setData('text/plain', blk.dataset.id); } catch {}
  });
  blk.addEventListener('dragover', (e) => {
    e.preventDefault();
    blk.classList.add('over');
  });
  blk.addEventListener('dragleave', () => blk.classList.remove('over'));
  blk.addEventListener('drop', (e) => {
    e.preventDefault();
    blk.classList.remove('over');
    const srcId = dragSrc ? dragSrc.dataset.id : (e.dataTransfer && e.dataTransfer.getData('text/plain'));
    const src = dragSrc || (srcId && blockList.querySelector(`[data-id="${srcId}"]`));
    if (src && src !== blk) {
      blockList.insertBefore(src, blk);
      dragMoves++;
      updateMetrics();
    }
    dragSrc = null;
  });
  // Also support pointer/mouse drag fallback for drivers that dispatch mouse drag without HTML5 DnD.
  blk.addEventListener('pointerdown', () => { dragSrc = blk; });
  blk.addEventListener('pointerup', () => {
    if (dragSrc && dragSrc !== blk) {
      blockList.insertBefore(dragSrc, blk);
      dragMoves++;
      updateMetrics();
    }
    dragSrc = null;
  });
});

updateMetrics();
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
        self.call("initialize", {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "block-bench", "version": "1.0"}})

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
        tmp_home = tempfile.mkdtemp(prefix="diri-cua-block-headless-")
        env["DIRI_CUA_BRIDGE_DIR"] = os.path.join(tmp_home, "no-bridge")
        env["DIRI_CUA_SETUP_HOME"] = os.path.join(tmp_home, "no-home")
        env["DIRI_CUA_FAST_WORKER"] = "1"
        env.pop("DIRI_SOCKET", None)
        env.pop("DIRI_SESSION_ID", None)
        env.pop("DIRIJOR_SOCKET", None)
        env.pop("DIRIJOR_SESSION_ID", None)

    cli = McpClient(bin_path, env)
    surf = None
    total_steps = 0
    total_calls = 0
    call_log = []
    t_start = time.perf_counter()

    def do_act(label: str, actions: list, extra: dict | None = None):
        nonlocal total_steps, total_calls
        args = {"surface": surf, "actions": actions}
        if extra:
            args.update(extra)
        txt, is_err, dt = cli.tool("cua_act", args)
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

        # 1. Surgical multi-span replace + sub-paragraph bold formatting in ONE batch!
        snap1 = do_act("surgical_edit_and_bold", [
            {"op": "fill", "role": "textbox", "name": "Document body", "select_text": "Q2 roadmap", "text": "Q3 release plan"},
            {"op": "fill", "role": "textbox", "name": "Document body", "select_text": "release notes"},
            {"op": "key", "key": "b", "mods": ["cmd"]},
        ])

        # 2. Slash command `/todo` -> select portaled option -> check inline checkbox!
        snap2 = do_act("slash_open_todo", [
            {"op": "fill", "role": "textbox", "name": "New block slash prompt", "text": "/"},
        ])
        assert "To-do list" in snap2, f"Portaled slash menu missing from snapshot:\n{snap2}"

        snap3 = do_act("slash_pick_todo_and_check", [
            {"op": "click", "role": "option", "name": "To-do list"},
            {"op": "click", "role": "checkbox", "name": "Verify macOS signing"},
        ])

        # 3. Slash command `/callout` -> pick Callout banner!
        do_act("slash_open_callout", [
            {"op": "fill", "role": "textbox", "name": "New block slash prompt", "text": "/"},
        ])
        do_act("slash_pick_callout", [
            {"op": "click", "role": "option", "name": "Callout banner"},
        ])

        # 4. Block drag-reorder + plain textarea surgical `select_text` replace in ONE batch!
        snap4 = do_act("drag_reorder_and_textarea_select", [
            {"op": "drag", "from_name": "Block 3: Rollout Plan", "to_name": "Block 1: Executive Summary"},
            {"op": "fill", "role": "textbox", "name": "Review comment", "select_text": "draft v1", "text": "final v2"},
        ])

        # Verify exact DOM state via snapshot metrics line (no extra eval needed, also double check!)
        total_ms = (time.perf_counter() - t_start) * 1000.0
        obs, _, _ = cli.tool("cua_observe", {"surface": surf, "mode": "tree"})

        # Check all assertions from the live metrics banner in the rendered page
        checks = {
            "surgical_replace": "Ship the Q3 release plan before Friday launch" in obs,
            "link_intact": "link=true" in obs,
            "bold_release_notes": "bold_notes=true" in obs,
            "todo_created": "todo=true" in obs,
            "todo_checked": "checked=true" in obs,
            "callout_created": "callout=true" in obs,
            "block_reordered": "order=b3,b1,b2" in obs,
            "textarea_surgical_replace": "Status: final v2 — approved by infra" in obs,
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
