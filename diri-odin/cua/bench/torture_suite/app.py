#!/usr/bin/env python3
"""PulseOps — realistic multi-view web application for benchmarking and stress-testing diri-cua.

Serves:
  - Main app on 127.0.0.1:<port>
  - Cross-origin iframe widget on 127.0.0.1:<xport> (distinct origin)
  - Ground-truth JSON grading API: GET /api/state, POST /api/reset

Patterns covered:
  1. Animated 120ms modal dialog with 5 heterogeneous fields:
     - Controlled text input (strict 'input' event required)
     - Custom ARIA combobox with portal listbox appended to document.body
     - Native <select>
     - <input type="date">
     - role="switch" toggle
     - contenteditable description pre-filled with signature (non-destructive insert/start)
  2. Drag-and-drop Kanban board (HTML5 DnD + Pointer Events)
  3. Nested Shadow DOM + Same-Origin iframe + Cross-Origin iframe
  4. Inner scrollable 75-row table + window.confirm() + <input type="file"> + console.error
  5. Unlabeled SVG icon-only toolbar (Set-of-Marks / vision test)
"""

import http.server
import json
import sys
import threading
import urllib.parse


def initial_state():
    return {
        "issues": [],
        "board": {
            "OPS-101": "Backlog",
            "OPS-102": "Backlog",
            "OPS-103": "In Progress",
        },
        "shadow_notes": [],
        "billing_codes": [],
        "cross_origin_approvals": [],
        "archived_rows": [],
        "uploads": [],
        "deploy_clicks": 0,
    }


STATE_LOCK = threading.Lock()
STATE = initial_state()


def render_main_html(cross_origin_url: str) -> str:
    return f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>PulseOps Workspace</title>
<style>
  :root {{
    --bg: #fafafa;
    --surface: #ffffff;
    --border: #e4e4e7;
    --text: #18181b;
    --muted: #71717a;
    --accent: #0f766e;
    --accent-hover: #115e59;
    --danger: #b91c1c;
    --radius: 8px;
  }}
  * {{ box-sizing: border-box; }}
  body {{
    margin: 0;
    font: 14px/1.45 -apple-system, BlinkMacSystemFont, "Inter", "Segoe UI", sans-serif;
    background: var(--bg);
    color: var(--text);
  }}
  .shell {{ display: grid; grid-template-columns: 210px 1fr; min-height: 100vh; }}
  nav {{
    background: var(--surface);
    border-right: 1px solid var(--border);
    padding: 18px 12px;
    display: flex;
    flex-direction: column;
    gap: 4px;
  }}
  .brand {{
    font-weight: 600;
    font-size: 15px;
    letter-spacing: -0.01em;
    padding: 6px 10px 14px;
    color: var(--text);
  }}
  .nav-btn {{
    text-align: left;
    background: transparent;
    border: 0;
    border-radius: 6px;
    padding: 8px 10px;
    font: inherit;
    color: var(--muted);
    cursor: pointer;
  }}
  .nav-btn[aria-current="page"] {{
    background: #f4f4f5;
    color: var(--text);
    font-weight: 500;
  }}
  main {{ padding: 24px 32px; max-width: 1040px; }}
  header.top {{
    display: flex;
    align-items: center;
    justify-content: space-between;
    margin-bottom: 20px;
  }}
  h1 {{ margin: 0; font-size: 20px; font-weight: 600; letter-spacing: -0.02em; }}
  h2 {{ margin: 0 0 10px; font-size: 15px; font-weight: 600; }}
  .btn {{
    border: 1px solid var(--border);
    background: var(--surface);
    color: var(--text);
    padding: 7px 13px;
    border-radius: 6px;
    font: 500 13px/1.2 inherit;
    cursor: pointer;
  }}
  .btn-primary {{
    background: var(--accent);
    border-color: var(--accent);
    color: #fff;
  }}
  .btn-primary:hover {{ background: var(--accent-hover); }}
  table {{ width: 100%; border-collapse: collapse; background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius); overflow: hidden; }}
  th, td {{ text-align: left; padding: 10px 12px; border-bottom: 1px solid var(--border); font-size: 13px; }}
  th {{ color: var(--muted); font-weight: 500; background: #fcfcfd; }}
  .view {{ display: none; }}
  .view.active {{ display: block; }}

  /* Modal dialog */
  .backdrop {{
    position: fixed;
    inset: 0;
    background: rgba(24, 24, 27, 0.32);
    display: flex;
    align-items: center;
    justify-content: center;
    z-index: 100;
  }}
  .modal {{
    width: 520px;
    max-width: 92vw;
    background: var(--surface);
    border: 1px solid var(--border);
    border-radius: 10px;
    padding: 20px 22px;
    box-shadow: 0 18px 40px rgba(0, 0, 0, 0.14);
  }}
  .field {{ margin-bottom: 12px; }}
  .field label {{ display: block; font-size: 12px; font-weight: 500; color: var(--muted); margin-bottom: 4px; }}
  .field input[type="text"], .field input[type="date"], .field select, .combo-btn, .rich-editor {{
    width: 100%;
    padding: 8px 10px;
    border: 1px solid var(--border);
    border-radius: 6px;
    font: inherit;
    background: #fff;
    color: var(--text);
  }}
  .combo-btn {{
    text-align: left;
    cursor: pointer;
    display: flex;
    justify-content: space-between;
    align-items: center;
  }}
  .rich-editor {{
    min-height: 82px;
    white-space: pre-wrap;
    outline: none;
  }}
  .rich-editor:focus {{ border-color: var(--accent); }}
  .row2 {{ display: grid; grid-template-columns: 1fr 1fr; gap: 12px; }}
  .switch-row {{ display: flex; align-items: center; justify-content: space-between; padding: 6px 0; }}
  .switch {{
    width: 38px; height: 22px; border-radius: 999px;
    border: 1px solid var(--border); background: #e4e4e7;
    position: relative; cursor: pointer; padding: 0;
  }}
  .switch[aria-checked="true"] {{ background: var(--accent); border-color: var(--accent); }}
  .switch::after {{
    content: ""; position: absolute; top: 2px; left: 2px;
    width: 16px; height: 16px; border-radius: 50%; background: #fff;
    transition: transform 120ms ease;
  }}
  .switch[aria-checked="true"]::after {{ transform: translateX(16px); }}
  .modal-actions {{ display: flex; justify-content: flex-end; gap: 8px; margin-top: 16px; }}

  /* Floating portal listbox for custom ARIA combobox */
  .portal-listbox {{
    position: fixed;
    z-index: 9999;
    background: #fff;
    border: 1px solid var(--border);
    border-radius: 8px;
    box-shadow: 0 12px 28px rgba(0,0,0,0.12);
    padding: 4px;
    min-width: 240px;
  }}
  .portal-option {{
    padding: 7px 10px;
    border-radius: 5px;
    cursor: pointer;
    font-size: 13px;
  }}
  .portal-option:hover, .portal-option[aria-selected="true"] {{ background: #f4f4f5; }}

  /* Kanban Board */
  .board {{ display: grid; grid-template-columns: repeat(3, 1fr); gap: 14px; }}
  .col {{
    background: #f4f4f5;
    border: 1px solid var(--border);
    border-radius: var(--radius);
    padding: 12px;
    min-height: 280px;
  }}
  .col h3 {{ margin: 0 0 10px; font-size: 13px; font-weight: 600; color: var(--muted); }}
  .card {{
    background: #fff;
    border: 1px solid var(--border);
    border-radius: 6px;
    padding: 10px 12px;
    margin-bottom: 8px;
    cursor: grab;
    user-select: none;
    font-size: 13px;
  }}

  /* Scrollable logs container */
  .scroll-pane {{
    height: 250px;
    overflow-y: auto;
    border: 1px solid var(--border);
    border-radius: var(--radius);
    background: #fff;
  }}
  .log-row {{
    display: flex; align-items: center; justify-content: space-between;
    padding: 8px 12px; border-bottom: 1px solid #f4f4f5; font-size: 13px;
  }}

  /* Embeds */
  .embed-grid {{ display: grid; grid-template-columns: 1fr; gap: 16px; }}
  .panel {{ background: #fff; border: 1px solid var(--border); border-radius: var(--radius); padding: 16px; }}
  iframe {{ width: 100%; height: 118px; border: 1px solid var(--border); border-radius: 6px; }}

  /* Unlabeled SVG toolbar */
  .icon-bar {{ display: flex; gap: 10px; margin-top: 12px; }}
  .icon-btn {{
    width: 44px; height: 44px; border-radius: 8px;
    border: 1px solid var(--border); background: #fff;
    display: inline-flex; align-items: center; justify-content: center;
    cursor: pointer;
  }}
  .icon-btn:hover {{ background: #f4f4f5; }}
  .toast {{
    position: fixed; right: 20px; bottom: 20px;
    background: #18181b; color: #fff; padding: 9px 14px;
    border-radius: 6px; font-size: 13px; z-index: 200;
  }}
</style>
</head>
<body>
<div class="shell">
  <nav aria-label="Workspace">
    <div class="brand">PulseOps</div>
    <button class="nav-btn" data-view="issues" aria-current="page">Issues</button>
    <button class="nav-btn" data-view="board">Board</button>
    <button class="nav-btn" data-view="embeds">Embeds</button>
    <button class="nav-btn" data-view="logs">Logs</button>
    <button class="nav-btn" data-view="canvas">Controls</button>
  </nav>

  <main>
    <!-- VIEW 1: ISSUES + 5-FIELD MODAL -->
    <section id="view-issues" class="view active">
      <header class="top">
        <h1>Issues</h1>
        <button id="btn-new-issue" class="btn btn-primary">New Issue</button>
      </header>
      <table aria-label="Issues list">
        <thead>
          <tr><th>Title</th><th>Assignee</th><th>Priority</th><th>Due Date</th><th>Urgent</th><th>Description</th></tr>
        </thead>
        <tbody id="issues-body">
          <tr><td colspan="6" style="color:var(--muted)">No issues created yet.</td></tr>
        </tbody>
      </table>
    </section>

    <!-- VIEW 2: KANBAN DRAG & DROP -->
    <section id="view-board" class="view">
      <header class="top"><h1>Board</h1></header>
      <div class="board">
        <div class="col" data-col="Backlog" role="region" aria-label="Backlog">
          <h3>Backlog</h3>
          <div class="card" draggable="true" data-card="OPS-101" role="button" aria-label="OPS-101 Audit SSL certs">OPS-101 Audit SSL certs</div>
          <div class="card" draggable="true" data-card="OPS-102" role="button" aria-label="OPS-102 Rotate staging keys">OPS-102 Rotate staging keys</div>
        </div>
        <div class="col" data-col="In Progress" role="region" aria-label="In Progress">
          <h3>In Progress</h3>
          <div class="card" draggable="true" data-card="OPS-103" role="button" aria-label="OPS-103 Refresh CDN config">OPS-103 Refresh CDN config</div>
        </div>
        <div class="col" data-col="Done" role="region" aria-label="Done">
          <h3>Done</h3>
        </div>
      </div>
    </section>

    <!-- VIEW 3: SHADOW DOM + SAME-ORIGIN & CROSS-ORIGIN IFRAMES -->
    <section id="view-embeds" class="view">
      <header class="top"><h1>Embeds</h1></header>
      <div class="embed-grid">
        <div class="panel">
          <h2>Quick Note</h2>
          <pulse-quick-note></pulse-quick-note>
        </div>
        <div class="panel">
          <h2>Billing Frame</h2>
          <iframe id="same-origin-frame" title="Billing" src="/embed/billing"></iframe>
        </div>
        <div class="panel">
          <h2>External Approval Frame</h2>
          <iframe id="cross-origin-frame" title="External Approval" src="{cross_origin_url}"></iframe>
        </div>
      </div>
    </section>

    <!-- VIEW 4: INNER SCROLL + CONFIRM + UPLOAD + CONSOLE -->
    <section id="view-logs" class="view">
      <header class="top">
        <h1>Audit Logs</h1>
        <div style="display:flex;gap:8px;align-items:center">
          <input id="file-upload" type="file" aria-label="Attach Report">
          <button id="btn-diag" class="btn">Trigger Diagnostic</button>
        </div>
      </header>
      <div id="upload-status" style="margin-bottom:10px;color:var(--muted);font-size:13px"></div>
      <div id="logs-scroll" class="scroll-pane" role="region" aria-label="Audit entries"></div>
    </section>

    <!-- VIEW 5: UNLABELED ICON TOOLBAR (SoM) -->
    <section id="view-canvas" class="view">
      <header class="top"><h1>Controls</h1></header>
      <p style="color:var(--muted);margin-top:0">Unlabeled icon actions (third button triggers deploy).</p>
      <div class="icon-bar">
        <button class="icon-btn" id="icon-play"><svg width="18" height="18" viewBox="0 0 24 24" fill="currentColor"><polygon points="6,4 20,12 6,20"/></svg></button>
        <button class="icon-btn" id="icon-stop"><svg width="18" height="18" viewBox="0 0 24 24" fill="currentColor"><rect x="5" y="5" width="14" height="14" rx="2"/></svg></button>
        <button class="icon-btn" id="icon-deploy"><svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2"/></svg></button>
      </div>
      <div id="deploy-status" style="margin-top:12px;font-size:13px;color:var(--muted)">Deploys: 0</div>
    </section>
  </main>
</div>

<div id="modal-root"></div>
<div id="toast-root"></div>

<script>
const ASSIGNEES = ["Elena Vance", "Marcus Chen", "Priya Nair", "Tomasz Kowalski", "Nadia Okafor"];

function showToast(msg) {{
  const root = document.getElementById('toast-root');
  root.innerHTML = '';
  const el = document.createElement('div');
  el.className = 'toast';
  el.textContent = msg;
  root.appendChild(el);
  setTimeout(() => {{ if (el.parentNode) el.remove(); }}, 2400);
}}

// Navigation
document.querySelectorAll('.nav-btn').forEach(btn => {{
  btn.addEventListener('click', () => {{
    const target = btn.dataset.view;
    document.querySelectorAll('.nav-btn').forEach(b => b.removeAttribute('aria-current'));
    btn.setAttribute('aria-current', 'page');
    document.querySelectorAll('.view').forEach(v => v.classList.remove('active'));
    document.getElementById('view-' + target).classList.add('active');
  }});
}});

// View 1: Animated 120ms Modal Dialog with 5 heterogeneous fields
let openPortal = null;
function closePortal() {{
  if (openPortal) {{ openPortal.remove(); openPortal = null; }}
}}

async function refreshIssues() {{
  const res = await fetch('/api/state');
  const st = await res.json();
  const body = document.getElementById('issues-body');
  if (!st.issues.length) {{
    body.innerHTML = '<tr><td colspan="6" style="color:var(--muted)">No issues created yet.</td></tr>';
    return;
  }}
  body.innerHTML = st.issues.map(it =>
    `<tr><td>${{it.title}}</td><td>${{it.assignee}}</td><td>${{it.priority}}</td><td>${{it.dueDate}}</td><td>${{it.urgent ? 'Yes' : 'No'}}</td><td>${{it.description}}</td></tr>`
  ).join('');
}}

function openIssueModal() {{
  const root = document.getElementById('modal-root');
  root.innerHTML = '';
  // Simulate realistic 120ms async modal mount / animation delay
  setTimeout(() => {{
    let formState = {{
      title: '',
      assignee: 'Unassigned',
      priority: 'Medium',
      dueDate: '',
      urgent: false
    }};
    const backdrop = document.createElement('div');
    backdrop.className = 'backdrop';
    backdrop.innerHTML = `
      <div class="modal" role="dialog" aria-modal="true" aria-label="New Issue">
        <h2>New Issue</h2>
        <div class="field">
          <label for="f-title">Title</label>
          <input id="f-title" type="text" placeholder="Short issue summary" aria-label="Title">
        </div>
        <div class="row2">
          <div class="field">
            <label for="f-assignee">Assignee</label>
            <button id="f-assignee" type="button" class="combo-btn" role="combobox" aria-label="Assignee" aria-expanded="false" aria-haspopup="listbox">Unassigned</button>
          </div>
          <div class="field">
            <label for="f-priority">Priority</label>
            <select id="f-priority" aria-label="Priority">
              <option value="Low">Low</option>
              <option value="Medium" selected>Medium</option>
              <option value="High">High</option>
              <option value="Urgent">Urgent</option>
            </select>
          </div>
        </div>
        <div class="row2">
          <div class="field">
            <label for="f-due">Due Date</label>
            <input id="f-due" type="date" aria-label="Due Date">
          </div>
          <div class="field">
            <label>Urgent</label>
            <div class="switch-row">
              <span style="font-size:13px">Escalate immediately</span>
              <button id="f-urgent" type="button" class="switch" role="switch" aria-label="Urgent" aria-checked="false"></button>
            </div>
          </div>
        </div>
        <div class="field">
          <label for="f-desc">Description</label>
          <div id="f-desc" class="rich-editor" contenteditable="true" role="textbox" aria-label="Description">\n\n---\nFiled via PulseOps</div>
        </div>
        <div class="modal-actions">
          <button id="btn-cancel-issue" type="button" class="btn">Cancel</button>
          <button id="btn-create-issue" type="button" class="btn btn-primary">Create Issue</button>
        </div>
      </div>`;
    root.appendChild(backdrop);

    const titleEl = backdrop.querySelector('#f-title');
    // Strict controlled input: only tracks 'input' event
    titleEl.addEventListener('input', (e) => {{ formState.title = e.target.value; }});

    const assigneeBtn = backdrop.querySelector('#f-assignee');
    assigneeBtn.addEventListener('click', () => {{
      if (openPortal) {{
        closePortal();
        assigneeBtn.setAttribute('aria-expanded', 'false');
        return;
      }}
      assigneeBtn.setAttribute('aria-expanded', 'true');
      const r = assigneeBtn.getBoundingClientRect();
      const lb = document.createElement('div');
      lb.className = 'portal-listbox';
      lb.setAttribute('role', 'listbox');
      lb.setAttribute('aria-label', 'Assignee options');
      lb.style.left = Math.round(r.left) + 'px';
      lb.style.top = Math.round(r.bottom + 4) + 'px';
      lb.style.width = Math.round(r.width) + 'px';
      ASSIGNEES.forEach(name => {{
        const opt = document.createElement('div');
        opt.className = 'portal-option';
        opt.setAttribute('role', 'option');
        opt.setAttribute('aria-selected', formState.assignee === name ? 'true' : 'false');
        opt.textContent = name;
        opt.addEventListener('click', () => {{
          formState.assignee = name;
          assigneeBtn.textContent = name;
          assigneeBtn.setAttribute('aria-expanded', 'false');
          closePortal();
        }});
        lb.appendChild(opt);
      }});
      document.body.appendChild(lb);
      openPortal = lb;
    }});

    const prioEl = backdrop.querySelector('#f-priority');
    prioEl.addEventListener('change', (e) => {{ formState.priority = e.target.value; }});

    const dueEl = backdrop.querySelector('#f-due');
    dueEl.addEventListener('change', (e) => {{ formState.dueDate = e.target.value; }});
    dueEl.addEventListener('input', (e) => {{ formState.dueDate = e.target.value; }});

    const urgentEl = backdrop.querySelector('#f-urgent');
    urgentEl.addEventListener('click', () => {{
      formState.urgent = !formState.urgent;
      urgentEl.setAttribute('aria-checked', formState.urgent ? 'true' : 'false');
    }});

    backdrop.querySelector('#btn-cancel-issue').addEventListener('click', () => {{
      closePortal();
      root.innerHTML = '';
    }});

    backdrop.querySelector('#btn-create-issue').addEventListener('click', async () => {{
      const descEl = backdrop.querySelector('#f-desc');
      const payload = {{
        title: formState.title,
        assignee: formState.assignee,
        priority: formState.priority,
        dueDate: formState.dueDate || dueEl.value,
        urgent: formState.urgent,
        description: descEl.innerText.trim()
      }};
      await fetch('/api/issues', {{
        method: 'POST',
        headers: {{ 'Content-Type': 'application/json' }},
        body: JSON.stringify(payload)
      }});
      closePortal();
      root.innerHTML = '';
      await refreshIssues();
      showToast('Created issue: ' + payload.title);
    }});
  }}, 120);
}}

document.getElementById('btn-new-issue').addEventListener('click', openIssueModal);

// View 2: Kanban Drag & Drop (supports BOTH HTML5 DragEvent AND Pointer Events!)
let draggedCard = null;
async function moveCard(cardEl, colEl) {{
  if (!cardEl || !colEl) return;
  const colName = colEl.dataset.col;
  const cardId = cardEl.dataset.card;
  colEl.appendChild(cardEl);
  await fetch('/api/board', {{
    method: 'POST',
    headers: {{ 'Content-Type': 'application/json' }},
    body: JSON.stringify({{ card: cardId, column: colName }})
  }});
  showToast(`Moved ${{cardId}} to ${{colName}}`);
}}
document.querySelectorAll('.card').forEach(card => {{
  card.addEventListener('dragstart', (e) => {{
    draggedCard = card;
    if (e.dataTransfer) e.dataTransfer.setData('text/plain', card.dataset.card);
  }});
  card.addEventListener('pointerdown', (e) => {{
    draggedCard = card;
  }});
}});
document.querySelectorAll('.col').forEach(col => {{
  col.addEventListener('dragover', (e) => {{ e.preventDefault(); }});
  col.addEventListener('drop', (e) => {{
    e.preventDefault();
    const id = (e.dataTransfer && e.dataTransfer.getData('text/plain')) || (draggedCard && draggedCard.dataset.card);
    const card = id ? document.querySelector(`.card[data-card="${{id}}"]`) : draggedCard;
    moveCard(card, col);
    draggedCard = null;
  }});
}});
document.addEventListener('pointerup', (e) => {{
  if (!draggedCard) return;
  const target = document.elementFromPoint(e.clientX, e.clientY);
  const col = target && target.closest ? target.closest('.col') : null;
  if (col && col !== draggedCard.parentElement) {{
    moveCard(draggedCard, col);
  }}
  draggedCard = null;
}});

// View 3: Open Shadow DOM Web Component
class PulseQuickNote extends HTMLElement {{
  constructor() {{
    super();
    const sh = this.attachShadow({{ mode: 'open' }});
    sh.innerHTML = `
      <style>
        .row {{ display: flex; gap: 8px; }}
        input {{ flex: 1; padding: 7px 10px; border: 1px solid #e4e4e7; border-radius: 6px; font: inherit; }}
        button {{ padding: 7px 12px; border: 0; border-radius: 6px; background: #0f766e; color: #fff; cursor: pointer; font: 500 13px inherit; }}
        .out {{ margin-top: 8px; font-size: 12px; color: #71717a; }}
      </style>
      <div class="row">
        <input type="text" aria-label="Shadow Note" placeholder="Enter quick note">
        <button type="button">Save Note</button>
      </div>
      <div class="out"></div>
    `;
    const inp = sh.querySelector('input');
    const btn = sh.querySelector('button');
    const out = sh.querySelector('.out');
    btn.addEventListener('click', async () => {{
      const note = inp.value.trim();
      await fetch('/api/shadow_note', {{
        method: 'POST',
        headers: {{ 'Content-Type': 'application/json' }},
        body: JSON.stringify({{ note }})
      }});
      out.textContent = 'Saved: ' + note;
    }});
  }}
}}
customElements.define('pulse-quick-note', PulseQuickNote);

// Cross-origin postMessage bridge
window.addEventListener('message', async (ev) => {{
  if (ev.data && ev.data.type === 'pulse_xorigin_approve') {{
    await fetch('/api/cross_origin_approve', {{
      method: 'POST',
      headers: {{ 'Content-Type': 'application/json' }},
      body: JSON.stringify({{ approver: ev.data.approver }})
    }});
    showToast('Approved by ' + ev.data.approver);
  }}
}});

// View 4: 75-row Inner Scrollable Table + window.confirm + upload + console.error
const logsPane = document.getElementById('logs-scroll');
for (let i = 1; i <= 75; i++) {{
  const id = 'ROW-' + String(i).padStart(2, '0');
  const row = document.createElement('div');
  row.className = 'log-row';
  row.innerHTML = `<span>${{id}} — Worker checkpoint #${{i}}</span><button type="button" class="btn" aria-label="Archive ${{id}}">Archive</button>`;
  row.querySelector('button').addEventListener('click', async () => {{
    if (window.confirm('Archive ' + id + '?')) {{
      await fetch('/api/archived', {{
        method: 'POST',
        headers: {{ 'Content-Type': 'application/json' }},
        body: JSON.stringify({{ row: id }})
      }});
      row.style.opacity = '0.45';
      showToast('Archived ' + id);
    }}
  }});
  logsPane.appendChild(row);
}}

document.getElementById('file-upload').addEventListener('change', async (e) => {{
  const f = e.target.files && e.target.files[0];
  if (!f) return;
  const text = await f.text();
  await fetch('/api/upload', {{
    method: 'POST',
    headers: {{ 'Content-Type': 'application/json' }},
    body: JSON.stringify({{ name: f.name, size: text.length }})
  }});
  document.getElementById('upload-status').textContent = `Attached: ${{f.name}} (${{text.length}} bytes)`;
}});

document.getElementById('btn-diag').addEventListener('click', () => {{
  console.error('PULSE_ERR_409: schema mismatch on ledger sync');
  showToast('Diagnostic emitted');
}});

// View 5: Unlabeled Icon Toolbar
document.getElementById('icon-deploy').addEventListener('click', async () => {{
  const res = await fetch('/api/deploy', {{ method: 'POST' }});
  const data = await res.json();
  document.getElementById('deploy-status').textContent = 'Deploys: ' + data.deploy_clicks;
}});

// Cursor overlay audit hook (read-only)
window.__pulseCursorAudit = () => {{
  const host = document.getElementById('__diri_cursor');
  return {{
    present: !!host,
    pos: host && host.__pos ? host.__pos : null
  }};
}};
</script>
</body>
</html>
"""


BILLING_FRAME_HTML = """<!doctype html>
<html><body style="margin:10px;font:13px -apple-system,sans-serif">
  <div style="display:flex;gap:8px;align-items:center">
    <input id="cc" type="text" aria-label="Cost Center" placeholder="Cost center code" style="flex:1;padding:6px 8px;border:1px solid #d4d4d8;border-radius:6px">
    <button id="apply" type="button" style="padding:6px 12px;border:0;border-radius:6px;background:#0f766e;color:#fff;cursor:pointer">Apply Code</button>
  </div>
  <div id="msg" style="margin-top:6px;color:#71717a"></div>
  <script>
    document.getElementById('apply').addEventListener('click', async () => {
      const code = document.getElementById('cc').value.trim();
      await fetch('/api/billing', { method: 'POST', headers: {'Content-Type':'application/json'}, body: JSON.stringify({ code }) });
      document.getElementById('msg').textContent = 'Applied: ' + code;
    });
  </script>
</body></html>
"""

CROSS_ORIGIN_FRAME_HTML = """<!doctype html>
<html><body style="margin:10px;font:13px -apple-system,sans-serif">
  <div style="display:flex;gap:8px;align-items:center">
    <input id="approver" type="text" aria-label="External Approver" placeholder="Approver name" style="flex:1;padding:6px 8px;border:1px solid #d4d4d8;border-radius:6px">
    <button id="approve" type="button" style="padding:6px 12px;border:0;border-radius:6px;background:#0f766e;color:#fff;cursor:pointer">Approve</button>
  </div>
  <div id="status" style="margin-top:6px;color:#71717a"></div>
  <script>
    document.getElementById('approve').addEventListener('click', () => {
      const approver = document.getElementById('approver').value.trim();
      window.parent.postMessage({ type: 'pulse_xorigin_approve', approver }, '*');
      document.getElementById('status').textContent = 'Sent approval: ' + approver;
    });
  </script>
</body></html>
"""


def make_main_handler(cross_origin_url: str):
    main_html = render_main_html(cross_origin_url).encode("utf-8")
    drifted_html = (
        render_main_html(cross_origin_url)
        .replace('aria-label="Assignee"', 'aria-label="Assigned To"')
        .replace('aria-label="Due Date"', 'aria-label="Target Date"')
        .replace('>Create Issue<', '>Submit Issue<')
    ).encode("utf-8")
    billing_html = BILLING_FRAME_HTML.encode("utf-8")

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def _send(self, code: int, body: bytes, ctype: str = "application/json"):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _read_json(self):
            n = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(n) if n > 0 else b"{}"
            return json.loads(raw.decode("utf-8"))

        def do_GET(self):
            path = urllib.parse.urlparse(self.path).path
            if path in ("/", "/index.html"):
                self._send(200, main_html, "text/html; charset=utf-8")
            elif path == "/drifted":
                self._send(200, drifted_html, "text/html; charset=utf-8")
            elif path == "/embed/billing":
                self._send(200, billing_html, "text/html; charset=utf-8")
            elif path == "/api/state":
                with STATE_LOCK:
                    self._send(200, json.dumps(STATE).encode("utf-8"))
            else:
                self._send(404, b'{"error":"not found"}')

        def do_POST(self):
            path = urllib.parse.urlparse(self.path).path
            if path == "/api/reset":
                with STATE_LOCK:
                    STATE.clear()
                    STATE.update(initial_state())
                self._send(200, b'{"ok":true}')
            elif path == "/api/issues":
                data = self._read_json()
                with STATE_LOCK:
                    STATE["issues"].append(data)
                self._send(200, b'{"ok":true}')
            elif path == "/api/board":
                data = self._read_json()
                with STATE_LOCK:
                    STATE["board"][data["card"]] = data["column"]
                self._send(200, b'{"ok":true}')
            elif path == "/api/shadow_note":
                data = self._read_json()
                with STATE_LOCK:
                    STATE["shadow_notes"].append(data.get("note", ""))
                self._send(200, b'{"ok":true}')
            elif path == "/api/billing":
                data = self._read_json()
                with STATE_LOCK:
                    STATE["billing_codes"].append(data.get("code", ""))
                self._send(200, b'{"ok":true}')
            elif path == "/api/cross_origin_approve":
                data = self._read_json()
                with STATE_LOCK:
                    STATE["cross_origin_approvals"].append(data.get("approver", ""))
                self._send(200, b'{"ok":true}')
            elif path == "/api/archived":
                data = self._read_json()
                with STATE_LOCK:
                    STATE["archived_rows"].append(data.get("row", ""))
                self._send(200, b'{"ok":true}')
            elif path == "/api/upload":
                data = self._read_json()
                with STATE_LOCK:
                    STATE["uploads"].append(data)
                self._send(200, b'{"ok":true}')
            elif path == "/api/deploy":
                with STATE_LOCK:
                    STATE["deploy_clicks"] += 1
                    n = STATE["deploy_clicks"]
                self._send(200, json.dumps({"deploy_clicks": n}).encode("utf-8"))
            else:
                self._send(404, b'{"error":"not found"}')

    return Handler


class CrossOriginHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        body = CROSS_ORIGIN_FRAME_HTML.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def start_servers(port: int = 0):
    x_srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), CrossOriginHandler)
    x_port = x_srv.server_address[1]
    x_url = f"http://127.0.0.1:{x_port}/approval"
    main_srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), make_main_handler(x_url))
    m_port = main_srv.server_address[1]
    threading.Thread(target=x_srv.serve_forever, daemon=True).start()
    threading.Thread(target=main_srv.serve_forever, daemon=True).start()
    return main_srv, x_srv, f"http://127.0.0.1:{m_port}", x_url


if __name__ == "__main__":
    p = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    m_srv, x_srv, url, xurl = start_servers(p)
    print(f"PulseOps running at {url} (cross-origin iframe at {xurl})", flush=True)
    try:
        threading.Event().wait()
    except KeyboardInterrupt:
        m_srv.shutdown()
        x_srv.shutdown()
