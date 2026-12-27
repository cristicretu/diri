// Diri browser bridge (Manifest V3 service worker).
//
// The only input is the native messaging port to `diri-cua native-host`, which Chrome starts
// for this extension alone (allowed_origins in the host manifest). There is no
// onMessageExternal, no externally_connectable and no content script that talks back, so web
// pages and other extensions cannot send commands.
//
// Rules the code below enforces:
//   - Agents work in tabs they open, created with active:false in a tab group named after
//     their chat. The person's active tab and focused window never change.
//   - Any other tab is refused (code "not_agent_tab") until Diri approves it for that chat on
//     an approval card; diri-cua then sends "approve".
//   - Page text is read and acted on with scripts injected into the tab (no banner). The
//     debugger is attached only when a step needs trusted input or a screenshot, stays
//     attached across consecutive steps/frames so Chrome's debugging infobar never flickers
//     or reflows the page, and detaches immediately on release/close or after 15s idle.
//   - Idle means no timers: no keepalive, no polling, no alarms. Waits use timers only while a
//     command runs. __diriIdle() reports what is pending, for tests.
//   - Nothing here reads cookies or passwords, and page text is never logged.

const HOST = "dev.diri.odin";
// Written out, not read from the manifest: a browser started after an update can run its cached copy
// of this script beside the new manifest, and Diri has to see the old version to ask for a reload.
const VERSION = "1.8.1";

let port = null;
let timers = 0; // live timers started by sleep() / withTimeout()
let inflight = 0; // commands being handled
const attached = new Set(); // tabs the debugger is attached to right now
const detachTimers = new Map(); // tabId -> idle-detach timeout id (prevents banner flicker/reflows)
const screencasts = new Map(); // tabId -> { frames: [{ts, data}], lastTs, minGapMs, maxFrames }
const DETACH_IDLE_MS = 15000;
const pendingDialogs = new Map(); // tabId -> { type, message, defaultPrompt }
const armedDialogs = new Map(); // tabId -> { accept, promptText }
const tabCursors = new Map(); // tabId -> { x, y, nx, ny, mode, tint, who }
const tabHover = new Map(); // tabId -> { x, y, ts } (re-warms CSS :hover toolbars across 2-turn hover -> click)
const spawnedBy = new Map(); // openerTabId -> [newTabId] during an act batch
const activeGuard = new Map(); // windowId -> user's active tabId during an act batch
const reconnectStamps = []; // rate-limit clean host-reload reconnects (max 3/min)

// ── Ownership (survives service-worker restarts, cleared with the browser session) ──

let st = null; // { owned: {tabId: lane}, approved: {tabId: [lane]}, groups: {lane: groupId} }

async function state() {
  if (st) return st;
  const got = await chrome.storage.session.get("diri");
  st = got.diri || { owned: {}, approved: {}, groups: {} };
  return st;
}

async function save() {
  await markAgentTabs(st);
  return chrome.storage.session.set({ diri: st });
}

// Page timers from the first line of every document in an agent tab (see "Page timers in
// background tabs"). Injecting per tab after a navigation starts races the page's own inline
// scripts, so while agents own tabs:
//   - a session rule adds "Server-Timing: diri-agent" to documents loaded in those tab ids
//     (and only those), and
//   - timers-gate.js + timers.js are registered at document_start in the page world. The gate
//     reads the mark from the document's own navigation entry, synchronously, and in any other
//     tab timers.js returns before touching the page.
// With no agent tabs neither the rule nor the scripts exist. Both are cleared with the browser
// session, like the ownership they mirror. Documents without the mark (file:, about:blank, pages
// a site's service worker serves) still get timers.js from watchTab, as before.
const MARK_RULE = 1;
const EARLY_SCRIPT = "diri-timers";
let marked = null; // sorted tab ids the rule and scripts were last set up for
let marking = Promise.resolve(); // one update at a time, each from the ownership current then

function markAgentTabs(s) {
  marking = marking.then(() => markNow(s));
  return marking;
}

async function markNow(s) {
  const tabIds = Object.keys(s.owned).map(Number).sort((a, b) => a - b);
  const key = tabIds.join(",");
  if (key === marked) return;
  try {
    await chrome.declarativeNetRequest.updateSessionRules({
      removeRuleIds: [MARK_RULE],
      addRules: tabIds.length ? [{
        id: MARK_RULE,
        action: { type: "modifyHeaders", responseHeaders: [{ header: "Server-Timing", operation: "append", value: "diri-agent" }] },
        condition: { tabIds, resourceTypes: ["main_frame", "sub_frame"] },
      }] : [],
    });
    const have = (await chrome.scripting.getRegisteredContentScripts({ ids: [EARLY_SCRIPT] })).length > 0;
    if (tabIds.length && !have) {
      await chrome.scripting.registerContentScripts([{
        id: EARLY_SCRIPT, js: ["timers-gate.js", "timers.js"], matches: ["<all_urls>"], allFrames: true,
        runAt: "document_start", world: "MAIN", persistAcrossSessions: false,
      }]);
    } else if (!tabIds.length && have) {
      await chrome.scripting.unregisterContentScripts({ ids: [EARLY_SCRIPT] });
    }
    marked = key;
  } catch {}
}

function owns(s, lane, tabId) {
  return s.owned[tabId] === lane;
}

function mayUse(s, lane, tabId) {
  return owns(s, lane, tabId) || (s.approved[tabId] || []).includes(lane);
}

function fail(code, message) {
  const e = new Error(message);
  e.code = code;
  return e;
}

async function usableTab(msg) {
  const s = await state();
  const tabId = Number(msg.tab);
  let tab;
  try {
    tab = await chrome.tabs.get(tabId);
  } catch {
    throw fail("no_tab", "the tab is closed");
  }
  if (!mayUse(s, msg.lane, tabId)) {
    throw fail("not_agent_tab", "this tab belongs to the person; ask to use it first");
  }
  return tab;
}

// ── Timers that only exist while a command runs ──

function sleep(ms) {
  timers++;
  return new Promise((res) =>
    setTimeout(() => {
      timers--;
      res();
    }, ms),
  );
}

function withTimeout(promise, ms, onTimeout) {
  let id;
  timers++;
  const t = new Promise((res) => {
    id = setTimeout(() => res(onTimeout), ms);
  });
  return Promise.race([promise, t]).finally(() => {
    clearTimeout(id);
    timers--;
  });
}

globalThis.__diriIdle = () => ({ timers, inflight, attached: attached.size, connected: !!port });

// ── Tab groups ──

// chrome.tabGroups has nine fixed colours; pick the nearest to the agent's icon colour.
const GROUP_COLORS = {
  grey: [0x9a, 0xa0, 0xa6],
  blue: [0x4f, 0x8f, 0xfa],
  red: [0xe8, 0x45, 0x3c],
  yellow: [0xf9, 0xab, 0x00],
  green: [0x1e, 0x8e, 0x3e],
  pink: [0xe5, 0x2d, 0x9a],
  purple: [0xa1, 0x42, 0xf4],
  cyan: [0x12, 0xb5, 0xcb],
  orange: [0xd9, 0x78, 0x57],
};

export function groupColor(tint) {
  const m = /^#?([0-9a-f]{6})$/i.exec(tint || "");
  if (!m) return "green"; // the cursor's neutral emerald
  const v = parseInt(m[1], 16);
  const c = [(v >> 16) & 255, (v >> 8) & 255, v & 255];
  let best = "grey";
  let bd = Infinity;
  for (const [name, g] of Object.entries(GROUP_COLORS)) {
    const d = (c[0] - g[0]) ** 2 + (c[1] - g[1]) ** 2 + (c[2] - g[2]) ** 2;
    if (d < bd) {
      bd = d;
      best = name;
    }
  }
  return best;
}

async function laneGroup(s, lane) {
  const gid = s.groups[lane];
  if (gid === undefined) return null;
  try {
    return await chrome.tabGroups.get(gid);
  } catch {
    delete s.groups[lane];
    return null;
  }
}

// The window agent tabs go to: the chat's group window, else the last focused normal window.
async function targetWindow(s, lane) {
  const g = await laneGroup(s, lane);
  if (g) return g.windowId;
  try {
    const w = await chrome.windows.getLastFocused({ windowTypes: ["normal"] });
    if (w && w.id !== undefined) return w.id;
  } catch {}
  return null;
}

async function addToGroup(s, msg, tab) {
  const g = await laneGroup(s, msg.lane);
  if (g && g.windowId === tab.windowId) {
    await chrome.tabs.group({ groupId: g.id, tabIds: [tab.id] });
    if (msg.label && g.title !== msg.label) await chrome.tabGroups.update(g.id, { title: msg.label });
    return;
  }
  const gid = await chrome.tabs.group({ tabIds: [tab.id], createProperties: { windowId: tab.windowId } });
  await chrome.tabGroups.update(gid, { title: msg.label || "Agent", color: groupColor(msg.tint) });
  s.groups[msg.lane] = gid;
}

// ── Page scripts (serialized into the tab, isolated world) ──

// Compact page text: title, URL, then one line per block or control, with @eN refs stamped
// as data-diri-ref. Same output as diri-cua's headless bridge (agent_browser.odin).
function pageSnapshot() {
  if (window !== window.top && (window.innerWidth < 16 || window.innerHeight < 16 || document.visibilityState === 'hidden')) return null;
  const INTER = 'a[href],button,input:not([type=hidden]),select,textarea,summary,[role=button],[role=link],[role=tab],[role=checkbox],[role=radio],[role=menuitem],[role=option],[role=switch],[role=combobox],[role=textbox],[role=searchbox],[role=gridcell],[role=columnheader],[aria-checked],[contenteditable=""],[contenteditable=true]';
  const TG = window.__diriTG;
  if (!TG) return 'no-controls';
  const FIELD = 'input:not([type=hidden]):not([type=submit]):not([type=button]):not([type=reset]),select,textarea,[contenteditable=""],[contenteditable=true],[role=textbox],[role=searchbox],[role=combobox]';
  const SKIP = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEMPLATE: 1, HEAD: 1, META: 1, LINK: 1, svg: 1, SVG: 1, 'MJX-ASSISTIVE-MML': 1 };
  if (!window.__diriMO) {
    window.__diriLast = performance.now();
    window.__diriMO = new MutationObserver(() => { window.__diriLast = performance.now(); });
    window.__diriMO.observe(document, { subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ['class', 'style', 'hidden', 'aria-expanded', 'value'] });
  }
  const out = [];
  let n = window.__diriRefN || 0;
  const clean = (s) => (s || '').replace(/\s+/g, ' ').trim();
  const cut = (s, k) => (s.length > k ? s.slice(0, k - 1) + '…' : s);
  const q = JSON.stringify;
  const shown = (e) => {
    if (e.id === '__diri_cursor') return false;
    if (e.checkVisibility) {
      if (e.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true })) return true;
      const cs = getComputedStyle(e);
      return cs.display === 'contents' && cs.visibility !== 'hidden' && cs.opacity !== '0';
    }
    const cs = getComputedStyle(e);
    return cs.display !== 'none' && cs.visibility !== 'hidden';
  };
  const ref = (e) => {
    let id = e.getAttribute('data-diri-ref');
    if (!id) { id = 'e' + (++n); e.setAttribute('data-diri-ref', id); }
    return id;
  };
  const fpMap = (window.__diriRefFp = window.__diriRefFp || Object.create(null));
  const recordFp = (el, id, rl, lb) => {
    if (!el || !id) return;
    try {
      const r = el.getBoundingClientRect ? el.getBoundingClientRect() : null;
      const vw = Math.max(window.innerWidth || 1280, 1);
      const vh = Math.max(window.innerHeight || 900, 1);
      const sx = window.scrollX || 0, sy = window.scrollY || 0;
      fpMap[id] = {
        tag: el.tagName || '',
        role: rl || kind(el),
        label: lb !== undefined ? lb : name(el),
        x: r ? +(r.left / vw).toFixed(4) : 0,
        y: r ? +(r.top / vh).toFixed(4) : 0,
        w: r ? +(r.width / vw).toFixed(4) : 0,
        h: r ? +(r.height / vh).toFixed(4) : 0,
        dx: r ? +((r.left + sx) / vw).toFixed(4) : 0,
        dy: r ? +((r.top + sy) / vh).toFixed(4) : 0,
        sx, sy,
      };
    } catch {}
  };
  const kind = (e) => {
    const r = e.getAttribute('role');
    if (r) return r;
    const t = e.tagName;
    if (t === 'A') return 'link';
    if (t === 'BUTTON' || t === 'SUMMARY') return 'button';
    if (t === 'SELECT') return 'select';
    if (t === 'TEXTAREA') return 'textbox';
    if (t === 'INPUT') {
      const ty = (e.type || 'text').toLowerCase();
      if (ty === 'checkbox' || ty === 'radio') return ty;
      if (/^(submit|button|reset|image)$/.test(ty)) return 'button';
      if (ty === 'search') return 'searchbox';
      return 'textbox';
    }
    if (e.hasAttribute('aria-checked')) return 'checkbox';
    return e.isContentEditable ? 'textbox' : 'el';
  };
  const name = (e) => {
    let s = e.getAttribute('aria-label') || '';
    if (!s && e.labels && e.labels.length) s = e.labels[0].innerText;
    if (!s && e.tagName !== 'INPUT' && e.tagName !== 'TEXTAREA' && e.tagName !== 'SELECT') s = e.innerText || e.textContent;
    if (!s) s = e.getAttribute('placeholder') || e.getAttribute('title') || e.getAttribute('data-tooltip') || e.getAttribute('alt') || '';
    if (!clean(s) && e.matches(TG.ANY)) s = TG.near(e);
    if (!s && /^(INPUT|SELECT|TEXTAREA)$/.test(e.tagName)) s = e.getAttribute('name') || e.id || '';
    if (!s && e.tagName === 'INPUT' && /^(submit|button|reset)$/i.test(e.type)) s = e.value;
    return cut(clean(s), 100);
  };
  // at: what takes the click when the input itself is hidden.
  const control = (e, at) => {
    const targetEl = at || e;
    const rid = ref(targetEl);
    const rk = kind(e);
    const l = name(e);
    recordFp(targetEl, rid, rk, l);
    let s = '@' + rid + ' ' + rk;
    if (l) s += ' ' + q(l);
    if (e.tagName === 'A') {
      const h = e.getAttribute('href') || '';
      if (h && !h.startsWith('javascript:')) s += ' -> ' + cut(h, 80);
    }
    if (e.matches(FIELD)) {
      let v = e.tagName === 'SELECT' ? (e.selectedOptions[0] ? e.selectedOptions[0].text : '') : (e.isContentEditable ? e.innerText : e.value);
      if (v && e.type === 'password') v = '••••';
      if (v) s += ' val=' + q(cut(clean(v), 80));
    }
    if (e.checked || e.getAttribute('aria-checked') === 'true') s += ' checked';
    else if (at || e.getAttribute('aria-checked') === 'false') s += ' unchecked';
    if (e.getAttribute('aria-expanded') === 'true') s += ' expanded';
    if (e.getAttribute('aria-selected') === 'true') s += ' selected';
    if (e.getAttribute('aria-pressed') === 'true' || e.getAttribute('data-state') === 'on' || (e.classList && (e.classList.contains('ProseMirror-menu-active') || (e.classList.contains('active') && e.closest && e.closest('[role=toolbar],.toolbar,.floating-text-format-popup'))))) s += ' pressed';
    const sort = e.getAttribute('aria-sort');
    if (sort && sort !== 'none') s += ' sort=' + sort;
    if (e.required || e.getAttribute('aria-required') === 'true') s += ' required';
    if (e.disabled || e.getAttribute('aria-disabled') === 'true') s += ' disabled';
    if (document.activeElement === e) s += ' focused';
    return s;
  };
  const inline = (e) => {
    let s = '';
    for (const c of e.childNodes) {
      if (c.nodeType === 3) { s += c.data; continue; }
      if (c.nodeType !== 1 || SKIP[c.tagName] || !shown(c)) continue;
      if (c.matches(INTER)) {
        let lbl = name(c) || kind(c);
        const r = c.getAttribute('role');
        if (r === 'gridcell') {
          const val = cut(clean(c.innerText || c.textContent), 60);
          if (val && val !== lbl && !lbl.includes(val)) lbl += ': ' + val;
        }
        const sort = r === 'columnheader' ? c.getAttribute('aria-sort') : '';
        if (sort && sort !== 'none') lbl += ' sort=' + sort;
        const cid = ref(c);
        recordFp(c, cid, kind(c), name(c));
        s += ' [' + lbl + '](@' + cid + ') ';
      }
      else s += ' ' + inline(c) + ' ';
    }
    return s;
  };
  const seen = new WeakSet();
  const walk = (e) => {
    if (!e || seen.has(e) || out.length > 6000 || SKIP[e.tagName] || !shown(e)) return;
    seen.add(e);
    if (e.tagName === 'IFRAME') {
      try {
        const doc = e.contentDocument;
        if (doc && doc.body) { walk(doc.body); return; }
      } catch {}
      const r = e.getBoundingClientRect();
      if (r.width >= 32 && r.height >= 24) {
        const lbl = cut(clean(e.getAttribute('title') || e.getAttribute('aria-label') || e.getAttribute('src') || 'embedded frame'), 80);
        out.push('@' + ref(e) + ' iframe ' + q(lbl));
      }
      return;
    }
    if (e.tagName === 'CANVAS') {
      const r = e.getBoundingClientRect();
      if (r.width >= 48 && r.height >= 32) {
        const lbl = cut(clean(e.getAttribute('aria-label') || e.getAttribute('title') || `${Math.round(r.width)}x${Math.round(r.height)}`), 60);
        out.push('@' + ref(e) + ' canvas ' + q(lbl));
      }
      return;
    }
    if (e.matches(INTER)) {
      out.push(control(e));
      const r = e.getAttribute('role');
      if (r === 'gridcell' && e.querySelector(INTER)) {
        for (const c of e.children) walk(c);
      } else if (e.isContentEditable && e.querySelector('[role=checkbox],input[type=checkbox]')) {
        for (const cb of e.querySelectorAll('[role=checkbox],input[type=checkbox]')) {
          if (!seen.has(cb) && shown(cb)) { seen.add(cb); out.push(control(cb)); }
        }
      }
      return;
    }
    const hidden = TG.box(e);
    if (hidden) {
      seen.add(hidden);
      out.push(control(hidden, e));
      for (const c of e.querySelectorAll(INTER)) if (!seen.has(c) && shown(c)) { seen.add(c); out.push(control(c)); }
      return;
    }
    if (e.getAttribute('role') === 'dialog' || e.getAttribute('aria-modal') === 'true' || (e.tagName === 'DIALOG' && e.open)) {
      const dl = clean(e.getAttribute('aria-label') || '');
      if (dl) out.push('## [dialog] ' + q(cut(dl, 80)));
    }
    const h = /^H([1-6])$/.exec(e.tagName);
    const pre = h ? '#'.repeat(+h[1]) + ' ' : (e.tagName === 'LI' ? '- ' : '');
    if (e.childElementCount === 0 && !e.shadowRoot) {
      const t = clean(e.textContent);
      if (t) {
        const line = pre + cut(t, 400);
        if (line !== out[out.length - 1]) out.push(line);
      }
      return;
    }
    if (e !== document.body && !e.shadowRoot && e.childElementCount <= 12) {
      const isRowTag = !!(h || /^(LI|P|TR|TD|TH|DT|DD|LABEL|FIGCAPTION|BLOCKQUOTE)$/.test(e.tagName));
      const noNestedBlock = isRowTag ? !e.querySelector('ul,ol,table,section,article') : !e.querySelector('h1,h2,h3,h4,h5,h6,p,li,tr,ul,ol,table,div,section,article');
      if (noNestedBlock) {
        const rawTxt = clean(e.textContent);
        if (rawTxt.length > 0 && rawTxt.length <= 240 && !e.querySelector(FIELD + ',iframe,canvas,[aria-checked],[role=checkbox],[role=radio],[role=switch]') && ![...e.querySelectorAll('label')].some(TG.box) && e.querySelectorAll(INTER).length <= 4) {
          const line = cut(clean(inline(e)), 400);
          if (line && line !== out[out.length - 1]) out.push(pre + line);
          return;
        }
      }
    }
    let buf = '';
    const flush = () => { const t = clean(buf); if (t) out.push(cut(t, 400)); buf = ''; };
    for (const c of e.childNodes) {
      if (c.nodeType === 3) buf += c.data;
      else if (c.nodeType === 1) { flush(); walk(c); }
    }
    flush();
    if (e.shadowRoot) for (const c of e.shadowRoot.children) walk(c);
  };
  if (document.body) {
    // Surface visible open dialogs/compose modals and portaled autocomplete/menu popovers first
    // so long inboxes or chat histories never push them past max_chars.
    const dlgs = document.querySelectorAll('[role="dialog"],[aria-modal="true"],dialog[open],[role="listbox"],[role="menu"]');
    for (const dlg of dlgs) {
      if (!seen.has(dlg) && shown(dlg)) {
        const r = dlg.getBoundingClientRect();
        if (r.width >= 80 && r.height >= 28) walk(dlg);
      }
    }
    walk(document.body);
  }
  window.__diriRefN = n;
  const isPdf = document.contentType === 'application/pdf' || (out.length === 0 && !!document.querySelector('embed[type="application/pdf"]'));
  if (isPdf) out.push('__DIRI_PDF__');
  if (window !== window.top) {
    let sameOrigin = false;
    try { sameOrigin = !!window.frameElement; } catch {}
    if (sameOrigin) return null; // already walked inline by the parent frame
    if (out.length === 0) return null;
    return { xorigin: true, origin: location.origin || location.href, lines: out };
  }
  return document.title + '\n' + location.href + '\n' + out.join('\n');
}

// Set-of-Marks @ref boxes for browser screenshots: tags each visible interactive element and
// returns its viewport box. Nothing is drawn in the page (a tab the person is looking at would
// flash); the worker draws the marks onto the captured image (drawMarks).
function pageMarks() {
  const INTER = 'a[href],button,input:not([type=hidden]),select,textarea,summary,[role=button],[role=link],[role=tab],[role=checkbox],[role=radio],[role=menuitem],[role=option],[role=switch],[role=combobox],[role=textbox],[role=searchbox],[role=gridcell],[role=columnheader],[aria-checked],[contenteditable=""],[contenteditable=true]';
  const TG = window.__diriTG;
  if (!TG) return 'no-controls';
  const old = document.getElementById('__diri_som');
  if (old) old.remove(); // left by an older extension
  let n = window.__diriRefN || 0;
  const marks = [];
  const mark = (root, ox, oy) => {
    if (!root || marks.length >= 120) return;
    const list = root.querySelectorAll ? root.querySelectorAll(INTER) : [];
    for (const c of list) {
      if (marks.length >= 120) break;
      if (c.id === '__diri_cursor') continue;
      const el = c.matches(TG.BOX) ? TG.stand(c) || c : c;
      if (el.checkVisibility && !el.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true })) continue;
      const r = el.getBoundingClientRect();
      if (r.width < 6 || r.height < 6) continue;
      const x = r.left + ox, y = r.top + oy;
      if (x + r.width < 0 || y + r.height < 0 || x > innerWidth || y > innerHeight) continue;
      let id = el.getAttribute('data-diri-ref');
      if (!id) { id = 'e' + (++n); el.setAttribute('data-diri-ref', id); }
      marks.push({ id, x: Math.round(x), y: Math.round(y), w: Math.round(r.width), h: Math.round(r.height) });
    }
    for (const el of (root.querySelectorAll ? root.querySelectorAll('*') : [])) {
      if (marks.length >= 120) break;
      if (el.shadowRoot) mark(el.shadowRoot, ox, oy);
      if (el.tagName === 'IFRAME') {
        try {
          if (el.contentDocument) {
            const fr = el.getBoundingClientRect();
            mark(el.contentDocument, ox + fr.left, oy + fr.top);
          }
        } catch {}
      }
    }
  };
  mark(document, 0, 0);
  window.__diriRefN = n;
  return { marks };
}

// Draws Set-of-Marks boxes and @ref labels in CSS pixels (the caller sets the transform), the
// way the old in-page overlay looked.
function drawMarks(ctx, marks) {
  ctx.font = '700 10px -apple-system, system-ui, monospace';
  ctx.textBaseline = 'middle';
  for (const m of marks) {
    ctx.strokeStyle = '#e11d48';
    ctx.lineWidth = 1.5;
    ctx.beginPath();
    ctx.roundRect(m.x + 0.75, m.y + 0.75, Math.max(0, m.w - 1.5), Math.max(0, m.h - 1.5), 3);
    ctx.stroke();
  }
  for (const m of marks) {
    const label = '@' + m.id;
    const lx = Math.max(0, m.x), ly = Math.max(0, m.y - 14);
    const lw = ctx.measureText(label).width + 8;
    ctx.save();
    ctx.shadowColor = 'rgba(0,0,0,.35)';
    ctx.shadowBlur = 2;
    ctx.shadowOffsetY = 1;
    ctx.fillStyle = '#e11d48';
    ctx.beginPath();
    ctx.roundRect(lx, ly, lw, 14, 3);
    ctx.fill();
    ctx.restore();
    ctx.fillStyle = '#fff';
    ctx.fillText(label, lx + 4, ly + 7.5);
  }
}

// Reads actual pixel width/height from a base64 JPEG's SOF marker without bitmap decoding.
function jpegSize(b64) {
  try {
    const headLen = Math.min(b64.length, 87380) & ~3;
    const bin = atob(b64.slice(0, headLen));
    const n = bin.length;
    if (n < 4 || bin.charCodeAt(0) !== 0xff || bin.charCodeAt(1) !== 0xd8) return null;
    let i = 2;
    while (i + 3 < n) {
      if (bin.charCodeAt(i) !== 0xff) { i++; continue; }
      while (i < n && bin.charCodeAt(i) === 0xff) i++;
      if (i >= n) break;
      const m = bin.charCodeAt(i++);
      if (m === 0xda) break; // SOS: image data begins
      if (m === 0xd8 || m === 0xd9 || m === 0x01 || (m >= 0xd0 && m <= 0xd7)) continue;
      if (i + 1 >= n) break;
      const segLen = (bin.charCodeAt(i) << 8) | bin.charCodeAt(i + 1);
      if (segLen < 2) break;
      if (m >= 0xc0 && m <= 0xcf && m !== 0xc4 && m !== 0xc8 && m !== 0xcc) {
        if (i + 6 >= n) break;
        const h = (bin.charCodeAt(i + 3) << 8) | bin.charCodeAt(i + 4);
        const w = (bin.charCodeAt(i + 5) << 8) | bin.charCodeAt(i + 6);
        if (w > 0 && h > 0) return { w, h };
        break;
      }
      i += segLen;
    }
  } catch {}
  return null;
}

// Scales/crops a capture down to the size the model gets (and draws the marks) here in the
// worker, so a visible tab never redraws at another scale.
async function shrinkShot(b64, scale, cssW, marks, quality = 0.6, crop = null) {
  const bin = atob(b64);
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  const bmp = await createImageBitmap(new Blob([bytes], { type: 'image/jpeg' }));
  let sx = 0, sy = 0, sw = bmp.width, sh = bmp.height;
  if (crop && crop.vw > 0 && crop.vh > 0) {
    const px = bmp.width / crop.vw;
    const py = bmp.height / crop.vh;
    sx = Math.max(0, Math.min(bmp.width - 1, Math.round(crop.x * px)));
    sy = Math.max(0, Math.min(bmp.height - 1, Math.round(crop.y * py)));
    sw = Math.max(1, Math.min(bmp.width - sx, Math.round(crop.w * px)));
    sh = Math.max(1, Math.min(bmp.height - sy, Math.round(crop.h * py)));
  }
  const w = Math.max(1, Math.round(sw * scale));
  const h = Math.max(1, Math.round(sh * scale));
  const canvas = new OffscreenCanvas(w, h);
  const ctx = canvas.getContext('2d');
  ctx.imageSmoothingQuality = 'high';
  ctx.drawImage(bmp, sx, sy, sw, sh, 0, 0, w, h);
  bmp.close();
  if (marks && marks.length) {
    const k = w / Math.max(cssW, 1);
    ctx.setTransform(k, 0, 0, k, 0, 0);
    drawMarks(ctx, marks);
  }
  const q = Math.max(0.1, Math.min(1, Number(quality) || 0.6));
  const out = new Uint8Array(await (await canvas.convertToBlob({ type: 'image/jpeg', quality: q })).arrayBuffer());
  let s = '';
  for (let i = 0; i < out.length; i += 0x8000) s += String.fromCharCode.apply(null, out.subarray(i, i + 0x8000));
  return { data: btoa(s), w, h };
}

// Combined page timer pump + DOM quiet probe in MAIN world: replaces two serial executeScript
// IPCs per settle poll with one call and ignores Diri's own cursor/rim overlay mutations.
function pagePumpQuiet() {
  if (!window.__diriMO) {
    window.__diriLast = performance.now();
    window.__diriMO = new MutationObserver((muts) => {
      for (let i = 0; i < muts.length; i++) {
        const t = muts[i].target;
        const el = t && t.nodeType === 1 ? t : (t && t.parentElement);
        if (el && el.closest && (el.closest('#__diri_cursor') || el.closest('#__diri_rim'))) continue;
        window.__diriLast = performance.now();
        break;
      }
    });
    window.__diriMO.observe(document, { subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ['class', 'style', 'hidden', 'aria-expanded', 'value'] });
  }
  const T = window.__diriT;
  let timers = 0, fetches = 0, sinceLoad = 1e9, ranAny = false, polls = 0, answering = false;
  if (T) {
    for (let round = 0; round < 50; round++) {
      const now = performance.now();
      let ran = false;
      for (const [id, t] of [...T.q]) {
        if (t.due > now) continue;
        T.q.delete(id);
        T.ct.call(window, id);
        ran = true;
        ranAny = true;
        try { t.fire ? t.fire(window) : t.fn.apply(window, t.a); } catch (e) { setTimeout(() => { throw e; }); }
      }
      if (!ran) break;
    }
    const now = performance.now();
    for (const t of T.q.values()) if (t.due - now < 1000) timers++;
    // Ignore long-lived streaming / long-poll fetches (>1500ms, e.g. Gmail channel/bind, Slack, SSE)
    // so settle() returns quickly instead of burning its entire cap on live apps.
    if (T.reqs && T.reqs.size > 0) {
      const settled = T.loaded && now - T.loaded >= 1500; // as with timers, a page still starting up gets its say
      for (const [rid, started] of T.reqs) {
        const why = T.side && T.side.get(rid); // no T.side: hooked by an older version of the extension
        if (why === 'poll' && settled) polls++;
        if (why === 'sent' || (why === 'poll' && settled)) continue;
        if (now - started < 1500) fetches++;
      }
    } else {
      fetches = T.f;
    }
    sinceLoad = T.loaded ? now - T.loaded : 0;
    // Such a page often changes by itself too, which hides whether the last input has shown its
    // effect: give that 300 ms, and any timer it started its turn.
    answering = polls > 0 && (now - T.act < 300 || [...T.q.values()].some((t) => t.own));
  }
  if (ranAny) window.__diriLast = performance.now();
  return {
    ready: document.readyState,
    quiet: performance.now() - window.__diriLast,
    href: location.href,
    timers,
    fetches,
    answering,
    sinceLoad,
    tracked: !!T,
  };
}

// Page timers in background tabs: Chrome wakes hidden pages' timers about once a second, so a
// page that renders 150 ms after load takes up to a second in an agent tab. timers.js runs in
// the page's own world before its scripts and keeps a list of short timers (and counts fetches
// in flight); while a command waits on the page, the worker's settle loop calls pagePump to
// run the timers that are due. When no command runs, nothing pumps and the browser's own
// timers fire as usual.
function pagePump() {
  const T = window.__diriT;
  if (!T) return;
  for (let round = 0; round < 50; round++) {
    const now = performance.now();
    let ran = false;
    for (const [id, t] of [...T.q]) {
      if (t.due > now) continue;
      T.q.delete(id);
      T.ct.call(window, id);
      ran = true;
      try { t.fire ? t.fire(window) : t.fn.apply(window, t.a); } catch (e) { setTimeout(() => { throw e; }); }
    }
    if (!ran) break;
  }
}

// Reads the full untruncated content + caret/selection state of one @ref (or semantic match),
// walking Shadow DOM and same-origin iframes so long rich-text editors aren't cut off at 80 chars.
function pageReadRef(sel, role, name, nth, maxChars) {
  const INTER = 'a[href],button,input:not([type=hidden]),select,textarea,summary,[role=button],[role=link],[role=tab],[role=checkbox],[role=radio],[role=menuitem],[role=option],[role=switch],[role=combobox],[role=textbox],[role=searchbox],[role=gridcell],[role=columnheader],[aria-checked],[contenteditable=""],[contenteditable=true]';
  const TG = window.__diriTG;
  if (!TG) return 'no-controls';
  const clean = (s) => (s || '').replace(/\s+/g, ' ').trim();
  const kind = (e) => {
    const r = e.getAttribute('role');
    if (r) return r;
    const t = e.tagName;
    if (t === 'A') return 'link';
    if (t === 'BUTTON' || t === 'SUMMARY') return 'button';
    if (t === 'SELECT') return 'select';
    if (t === 'TEXTAREA') return 'textbox';
    if (t === 'INPUT') {
      const ty = (e.type || 'text').toLowerCase();
      if (ty === 'checkbox' || ty === 'radio') return ty;
      if (/^(submit|button|reset|image)$/.test(ty)) return 'button';
      if (ty === 'search') return 'searchbox';
      return 'textbox';
    }
    if (e.hasAttribute('aria-checked')) return 'checkbox';
    return e.isContentEditable ? 'textbox' : t.toLowerCase();
  };
  const elLabel = (e) => {
    let s = e.getAttribute('aria-label') || '';
    if (!s && e.labels && e.labels.length) s = e.labels[0].innerText;
    if (!s && e.tagName !== 'INPUT' && e.tagName !== 'TEXTAREA' && e.tagName !== 'SELECT') s = e.innerText || e.textContent;
    if (!s) s = e.getAttribute('placeholder') || e.getAttribute('title') || e.getAttribute('data-tooltip') || e.getAttribute('alt') || '';
    if (!clean(s) && e.matches(TG.ANY)) s = TG.near(e);
    if (!s && /^(INPUT|SELECT|TEXTAREA)$/.test(e.tagName)) s = e.getAttribute('name') || e.id || '';
    return clean(s).slice(0, 120);
  };
  const findDeep = (root, doc, win) => {
    if (!root) return null;
    if (sel) {
      const direct = root.querySelector(sel);
      if (direct) return { el: direct, doc, win };
    }
    for (const el of root.querySelectorAll('*')) {
      if (el.shadowRoot) {
        const hit = findDeep(el.shadowRoot, doc, win);
        if (hit) return hit;
      }
      if (el.tagName === 'IFRAME') {
        try {
          if (el.contentDocument) {
            const hit = findDeep(el.contentDocument, el.contentDocument, el.contentWindow || win);
            if (hit) return hit;
          }
        } catch {}
      }
    }
    return null;
  };
  const findSemantic = (wantRole, wantName, wantNth) => {
    const rl = String(wantRole || '').trim().toLowerCase();
    const nl = String(wantName || '').trim().toLowerCase();
    const roleMatch = (k) => {
      if (!rl) return true;
      if (k === rl) return true;
      if ((rl === 'input' || rl === 'textfield' || rl === 'textarea') && (k === 'textbox' || k === 'searchbox' || k === 'combobox')) return true;
      if (rl === 'btn' && k === 'button') return true;
      if (rl === 'check' && (k === 'checkbox' || k === 'radio')) return true;
      return false;
    };
    let seen = 0;
    const scan = (root, doc, win) => {
      if (!root) return null;
      for (const c of root.querySelectorAll(INTER)) {
        if (c.id === '__diri_cursor') continue;
        if (roleMatch(kind(c)) && (!nl || elLabel(c).toLowerCase().includes(nl))) {
          if (seen === (wantNth || 0)) return { el: (c.matches(TG.BOX) && TG.stand(c)) || c, doc, win };
          seen++;
        }
      }
      for (const el of root.querySelectorAll('*')) {
        if (el.shadowRoot) { const hit = scan(el.shadowRoot, doc, win); if (hit) return hit; }
        if (el.tagName === 'IFRAME') {
          try { if (el.contentDocument) { const hit = scan(el.contentDocument, el.contentDocument, el.contentWindow || win); if (hit) return hit; } } catch {}
        }
      }
      return null;
    };
    return scan(document, document, window);
  };
  const found = sel ? findDeep(document, document, window) : ((role || name) ? findSemantic(role, name, nth) : null);
  if (!found) return { err: 'missing' };
  const { el, doc, win } = found;
  const ctl = TG.box(el) || el; // a label on screen can stand for a hidden checkbox
  let val = '';
  if (el.tagName === 'SELECT') val = el.selectedOptions[0] ? el.selectedOptions[0].text : '';
  else if (el.isContentEditable) val = el.innerText;
  else if ('value' in el) val = el.type === 'password' ? '••••' : String(el.value || '');
  else val = el.innerText || el.textContent || '';
  const totalLen = val.length;
  const lim = maxChars > 0 ? maxChars : 16000;
  const truncated = totalLen > lim;
  if (truncated) val = val.slice(0, lim);
  let selStart = -1, selEnd = -1, selectedText = '', formats = [], marks = [];
  if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') {
    selStart = el.selectionStart ?? -1;
    selEnd = el.selectionEnd ?? -1;
    if (selStart >= 0 && selEnd > selStart) selectedText = String(el.value || '').slice(selStart, selEnd).slice(0, 500);
  } else if (el.isContentEditable) {
    // Scan actual rich-text DOM structure (ProseMirror/TipTap/Lexical/Gmail) so agents can
    // deterministically verify bold, italic, headings, bullet/ordered lists, code, and links.
    try {
      const nBold = el.querySelectorAll('strong,b,[style*="font-weight: 700"],[style*="font-weight: 600"],[style*="font-weight: bold"]').length;
      const nItal = el.querySelectorAll('em,i,[style*="font-style: italic"]').length;
      const nUnd  = el.querySelectorAll('u,[style*="text-decoration: underline"]').length;
      const nHead = el.querySelectorAll('h1,h2,h3,h4,h5,h6').length;
      const nUl   = el.querySelectorAll('ul li').length;
      const nOl   = el.querySelectorAll('ol li').length;
      const nCode = el.querySelectorAll('code,pre').length;
      const nLink = el.querySelectorAll('a[href]').length;
      if (nBold) marks.push('bold(' + nBold + ')');
      if (nItal) marks.push('italic(' + nItal + ')');
      if (nUnd)  marks.push('underline(' + nUnd + ')');
      if (nHead) marks.push('heading(' + nHead + ')');
      if (nUl)   marks.push('bullet_list(' + nUl + ')');
      if (nOl)   marks.push('ordered_list(' + nOl + ')');
      if (nCode) marks.push('code(' + nCode + ')');
      if (nLink) marks.push('link(' + nLink + ')');
    } catch {}
    const s = win.getSelection && win.getSelection();
    if (s && s.rangeCount > 0 && s.anchorNode && el.contains(s.anchorNode)) {
      selectedText = s.toString().slice(0, 500);
      try {
        const rg = s.getRangeAt(0);
        const pre = doc.createRange();
        pre.selectNodeContents(el);
        pre.setEnd(rg.startContainer, rg.startOffset);
        selStart = Math.min(totalLen, pre.toString().length);
        selEnd = Math.min(totalLen, selStart + selectedText.length);
      } catch {}
      try {
        for (const f of ['bold', 'italic', 'underline']) {
          if (doc.queryCommandState && doc.queryCommandState(f)) formats.push(f);
        }
        const anc = s.anchorNode && (s.anchorNode.nodeType === 1 ? s.anchorNode : s.anchorNode.parentElement);
        if (anc && anc.closest) {
          const lnk = anc.closest('a[href]');
          if (lnk && el.contains(lnk)) formats.push('link(' + (lnk.getAttribute('href') || '').slice(0, 60) + ')');
          const hd = anc.closest('h1,h2,h3,h4,h5,h6');
          if (hd && el.contains(hd)) formats.push('block=' + hd.tagName.toLowerCase());
        }
      } catch {}
    }
  }
  const states = [];
  if (ctl.checked || el.getAttribute('aria-checked') === 'true') states.push('checked');
  else if (ctl !== el || el.getAttribute('aria-checked') === 'false') states.push('unchecked');
  if (el.getAttribute('aria-pressed') === 'true' || el.getAttribute('data-state') === 'on' || (el.classList && (el.classList.contains('ProseMirror-menu-active') || (el.classList.contains('active') && el.closest && el.closest('[role=toolbar],.toolbar,.floating-text-format-popup'))))) states.push('pressed');
  if (el.getAttribute('aria-expanded') === 'true') states.push('expanded');
  if (el.getAttribute('aria-selected') === 'true') states.push('selected');
  const sort = el.getAttribute('aria-sort');
  if (sort && sort !== 'none') states.push('sort=' + sort);
  if (ctl.disabled || el.getAttribute('aria-disabled') === 'true') states.push('disabled');
  const rc = el.getBoundingClientRect ? el.getBoundingClientRect() : null;
  const bbox = rc ? `${Math.round(rc.left)},${Math.round(rc.top)},${Math.round(rc.width)},${Math.round(rc.height)} (${win.innerWidth || 0}x${win.innerHeight || 0})` : '';
  return {
    tag: el.tagName.toLowerCase(),
    role: kind(ctl),
    label: elLabel(ctl),
    contenteditable: !!el.isContentEditable,
    focused: doc.activeElement === el || (doc.activeElement && el.contains(doc.activeElement)),
    value: val,
    total_length: totalLen,
    truncated,
    selection_start: selStart,
    selection_end: selEnd,
    selected_text: selectedText,
    formats: formats.join(','),
    marks: marks.join(','),
    states: states.join(' '),
    bbox,
  };
}

// Draws the agent cursor along a Cubic Bezier signature_arc with MinJerk easing,
// Arrow <-> I-beam caret <-> Grabbing hand morph, click squish, impact ripple, target highlight,
// and continuous persistent visibility across multi-minute LLM thinking gaps & navigations (0 JS timers).
function pageCursor(sel, nx, ny, tint, who, click, modeOrTyping, role, name, nth, prevPos, allowTextMatch, fastPath, refKey) {
  const mode = (modeOrTyping === 'typing' || modeOrTyping === 'grab' || modeOrTyping === 'arrow')
    ? modeOrTyping : (modeOrTyping ? 'typing' : 'arrow');
  const typing = mode === 'typing';
  const INTER = 'a[href],button,input:not([type=hidden]),select,textarea,summary,[role=button],[role=link],[role=tab],[role=checkbox],[role=radio],[role=menuitem],[role=option],[role=switch],[role=combobox],[role=textbox],[role=searchbox],[role=gridcell],[role=columnheader],[aria-checked],[contenteditable=""],[contenteditable=true]';
  const TG = window.__diriTG;
  if (!TG) return 'no-controls';
  const clean = (s) => (s || '').replace(/\s+/g, ' ').trim();
  const kind = (e) => {
    const r = e.getAttribute('role');
    if (r) return r;
    const t = e.tagName;
    if (t === 'A') return 'link';
    if (t === 'BUTTON' || t === 'SUMMARY') return 'button';
    if (t === 'SELECT') return 'select';
    if (t === 'TEXTAREA') return 'textbox';
    if (t === 'INPUT') {
      const ty = (e.type || 'text').toLowerCase();
      if (ty === 'checkbox' || ty === 'radio') return ty;
      if (/^(submit|button|reset|image)$/.test(ty)) return 'button';
      if (ty === 'search') return 'searchbox';
      return 'textbox';
    }
    if (e.hasAttribute('aria-checked')) return 'checkbox';
    return e.isContentEditable ? 'textbox' : 'el';
  };
  const elLabel = (e) => {
    let s = e.getAttribute('aria-label') || '';
    if (!s && e.labels && e.labels.length) s = e.labels[0].innerText;
    if (!s && e.tagName !== 'INPUT' && e.tagName !== 'TEXTAREA' && e.tagName !== 'SELECT') s = e.innerText || e.textContent;
    if (!s) s = e.getAttribute('placeholder') || e.getAttribute('title') || e.getAttribute('data-tooltip') || e.getAttribute('alt') || '';
    if (!clean(s) && e.matches(TG.ANY)) s = TG.near(e);
    if (!s && /^(INPUT|SELECT|TEXTAREA)$/.test(e.tagName)) s = e.getAttribute('name') || e.id || '';
    return clean(s);
  };
  const findDeep = (root, s, ox, oy) => {
    if (!root || !s) return null;
    const direct = root.querySelector(s);
    if (direct) return { el: direct, ox, oy };
    for (const el of root.querySelectorAll('*')) {
      if (el.shadowRoot) {
        const hit = findDeep(el.shadowRoot, s, ox, oy);
        if (hit) return hit;
      }
      if (el.tagName === 'IFRAME') {
        try {
          if (el.contentDocument) {
            const fr = el.getBoundingClientRect();
            const hit = findDeep(el.contentDocument, s, ox + fr.left + (el.clientLeft || 0), oy + fr.top + (el.clientTop || 0));
            if (hit) return hit;
          }
        } catch {}
      }
    }
    return null;
  };
  const isShown = (e) => {
    if (!e || e.id === '__diri_cursor' || e.id === '__diri_som') return false;
    if (e.checkVisibility) { try { return e.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true }); } catch {} }
    const w = (e.ownerDocument && e.ownerDocument.defaultView) || window;
    const cs = w.getComputedStyle ? w.getComputedStyle(e) : null;
    if (cs && (cs.display === 'none' || cs.visibility === 'hidden' || cs.opacity === '0')) return false;
    const r = e.getBoundingClientRect();
    return r.width > 0 && r.height > 0;
  };
  const findSemantic = (wantRole, wantName, wantNth) => {
    const rl = String(wantRole || '').trim().toLowerCase();
    const nl = String(wantName || '').trim().toLowerCase();
    const roleMatch = (k) => {
      if (!rl) return true;
      if (k === rl) return true;
      if ((rl === 'input' || rl === 'textfield' || rl === 'textarea') && (k === 'textbox' || k === 'searchbox' || k === 'combobox')) return true;
      if ((rl === 'select' || rl === 'dropdown') && (k === 'select' || k === 'combobox')) return true;
      if (rl === 'btn' && k === 'button') return true;
      if (rl === 'check' && (k === 'checkbox' || k === 'radio' || k === 'switch')) return true;
      if ((rl === 'cell' || rl === 'gridcell') && (k === 'gridcell' || k === 'cell')) return true;
      if ((rl === 'colheader' || rl === 'columnheader') && k === 'columnheader') return true;
      return false;
    };
    const inM = (el) => !!(el.closest && el.closest('[role=dialog],[aria-modal=true],dialog[open],[role=listbox],[role=menu]'));
    const hasModal = !![...document.querySelectorAll('[role=dialog],[aria-modal=true],dialog[open]')].find(isShown);
    const exact = [], partial = [], cands = [];
    const scan = (root, ox, oy) => {
      if (!root) return;
      for (const c of root.querySelectorAll(INTER)) {
        const box = c.matches(TG.BOX);
        const el = isShown(c) ? c : (box ? TG.stand(c) : null);
        if (!el) continue;
        if (!roleMatch(kind(c))) continue;
        const l = elLabel(c).toLowerCase();
        const id = box ? (c.getAttribute('name') || c.id || '').toLowerCase() : '';
        const m = hasModal && inM(el) ? 1 : 0;
        if (!nl || l === nl || id === nl) exact.push({ el, ox, oy, m });
        else if (l.includes(nl) || id.includes(nl)) partial.push({ el, ox, oy, m });
        else if (nl.length >= 3 && l.length >= 2) cands.push({ el, ox, oy, l, m });
      }
      for (const el of root.querySelectorAll('*')) {
        if (el.shadowRoot) scan(el.shadowRoot, ox, oy);
        if (el.tagName === 'IFRAME') {
          try {
            if (el.contentDocument) {
              const fr = el.getBoundingClientRect();
              scan(el.contentDocument, ox + fr.left + (el.clientLeft || 0), oy + fr.top + (el.clientTop || 0));
            }
          } catch {}
        }
      }
    };
    scan(document, 0, 0);
    const prio = (a) => a.filter((x) => x.m).concat(a.filter((x) => !x.m));
    const exL = prio(exact), paL = prio(partial);
    const list = exL.length > (wantNth || 0) ? exL : exL.concat(paL);
    if (list[wantNth || 0]) return { el: list[wantNth || 0].el, ox: list[wantNth || 0].ox, oy: list[wantNth || 0].oy };
    if (nl.length >= 3 && cands.length > 0 && !(wantNth || 0)) {
      const toks = nl.split(/[^a-z0-9]+/).filter((t) => t.length >= 2);
      const nums = nl.match(/\d+/g) || [];
      if (toks.length > 0) {
        // "Forums Setup" is a heading here, not a loose way to write the "Forums" link.
        if ([...document.querySelectorAll('h1,h2,h3,h4,h5,h6,p,span,div,td,li,legend,label')].some((x) => x.childElementCount < 3 && isShown(x) && clean(x.textContent).toLowerCase() === nl)) return null;
        let best = null, bestSc = 0;
        for (const c of cands) {
          if (nums.length > 0) {
            const ln = c.l.match(/\d+/g) || [];
            if (!nums.every((nm) => ln.includes(nm))) continue;
          }
          const lt = c.l.split(/[^a-z0-9]+/).filter((t) => t.length >= 2);
          if (!lt.length) continue;
          let hit = 0;
          for (const wt of toks) {
            if (lt.some((ct) => ct === wt || (wt.length >= 4 && ct.length >= 4 && (ct.startsWith(wt.slice(0, 4)) || wt.startsWith(ct.slice(0, 4)))))) hit++;
          }
          const raw = hit / toks.length;
          const sc = raw + (c.m ? 0.25 : 0);
          if (raw >= 0.5 && sc > bestSc) { bestSc = sc; best = c; }
        }
        if (best) return { el: best.el, ox: best.ox, oy: best.oy };
      }
    }
    // For hover-by-text (e.g. hovering a Slack/Discord message row to reveal its action bar),
    // match the tightest visible message/content block containing `wantName`.
    if (allowTextMatch && nl && !rl) {
      const BLOCK_SEL = '[role="listitem"],article,li,[data-message-id],[data-qa*="message"],[class*="message" i],tr,p,div';
      let bestBlock = null, bestArea = Infinity, bestOx = 0, bestOy = 0;
      const scanBlocks = (root, ox, oy) => {
        if (!root) return;
        for (const el of root.querySelectorAll(BLOCK_SEL)) {
          if (!isShown(el)) continue;
          const txt = clean(el.innerText || el.textContent).toLowerCase();
          if (!txt || !txt.includes(nl)) continue;
          const rc = el.getBoundingClientRect();
          if (rc.width < 12 || rc.height < 10) continue;
          const area = rc.width * rc.height;
          // Prefer semantic message rows over huge outer page containers, and tightest match among peers.
          const isMsgRow = el.matches('[role="listitem"],article,li,[data-message-id],[data-qa*="message"]');
          const score = isMsgRow ? area * 0.25 : area;
          if (score < bestArea) { bestArea = score; bestBlock = el; bestOx = ox; bestOy = oy; }
        }
      };
      scanBlocks(document, 0, 0);
      if (bestBlock) return { el: bestBlock, ox: bestOx, oy: bestOy };
    }
    return null;
  };
  let x, y, w = 1, h = 1, rx = 0, ry = 0;
  let hit = null;
  if (sel) hit = findDeep(document, sel, 0, 0);
  else if (role || name) hit = findSemantic(role, name, nth);
  let guardShadow = null;
  if ((fastPath === 'guard' || fastPath === 'shadow') && refKey) {
    const rk = String(refKey).replace(/^@/, '');
    const fp = (window.__diriRefFp && window.__diriRefFp[rk]) || null;
    const vw = Math.max(window.innerWidth || 1280, 1);
    const vh = Math.max(window.innerHeight || 900, 1);
    const regStr = (r) => {
      const rw = Math.min(0.5, Math.max(0.12, (r ? r.width / vw : 0.12) * 2));
      const rh = Math.min(0.5, Math.max(0.12, (r ? r.height / vh : 0.12) * 2));
      const cx = r ? (r.left + r.width / 2) / vw : (fp ? fp.x + fp.w / 2 : 0.5);
      const cy = r ? (r.top + r.height / 2) / vh : (fp ? fp.y + fp.h / 2 : 0.5);
      const gx = Math.max(0, Math.min(1 - rw, cx - rw / 2));
      const gy = Math.max(0, Math.min(1 - rh, cy - rh / 2));
      return `${gx.toFixed(3)},${gy.toFixed(3)},${rw.toFixed(3)},${rh.toFixed(3)}`;
    };
    const norm = (s) => clean(s).toLowerCase();
    let gReason = '', gDetail = '', gReg = regStr(null);
    const el = hit && hit.el;
    if (!el || !isShown(el)) {
      gReason = 'gone';
      gDetail = el ? 'element is hidden or zero-size' : 'element removed from DOM';
    } else if (fp) {
      const r0 = el.getBoundingClientRect();
      gReg = regStr(r0);
      const curTag = el.tagName || '';
      const curRole = kind(el);
      const curLbl = elLabel(el);
      const curW = r0.width / vw, curH = r0.height / vh;
      const sameScroll = Math.abs((window.scrollX || 0) - (fp.sx || 0)) < 2 && Math.abs((window.scrollY || 0) - (fp.sy || 0)) < 2;
      const curX = sameScroll ? (r0.left / vw) : ((r0.left + (window.scrollX || 0)) / vw);
      const curY = sameScroll ? (r0.top / vh) : ((r0.top + (window.scrollY || 0)) / vh);
      const expX = sameScroll ? fp.x : fp.dx;
      const expY = sameScroll ? fp.y : fp.dy;
      const pd = Math.max(Math.abs((curX + curW / 2) - (expX + fp.w / 2)), Math.abs((curY + curH / 2) - (expY + fp.h / 2)));
      const dwA = Math.abs(curW - fp.w), dhA = Math.abs(curH - fp.h);
      const sd = Math.max(dwA / Math.max(fp.w, 0.005), dhA / Math.max(fp.h, 0.005));
      if ((fp.tag && curTag !== fp.tag) || (fp.role && curRole && curRole !== fp.role)) {
        gReason = 'role_changed';
        gDetail = `expected ${fp.tag}/${fp.role}, got ${curTag}/${curRole}`;
      } else if (norm(fp.label) && norm(curLbl) !== norm(fp.label)) {
        gReason = 'relabelled';
        gDetail = `label changed from ${JSON.stringify(fp.label)} to ${JSON.stringify(curLbl)}`;
      } else if (fp.w > 0.001 && fp.h > 0.001 && pd > 0.04) {
        gReason = 'moved';
        gDetail = `center shifted by ${pd.toFixed(3)}`;
      } else if (fp.w > 0.001 && fp.h > 0.001 && sd > 0.35 && Math.max(dwA, dhA) > 0.015) {
        gReason = 'resized';
        gDetail = `size changed by ${Math.round(sd * 100)}%`;
      } else if (r0.bottom > 0 && r0.top < vh && r0.right > 0 && r0.left < vw) {
        const doc = el.ownerDocument || document;
        const topEl = doc.elementFromPoint(r0.left + r0.width / 2, r0.top + r0.height / 2);
        if (topEl && topEl !== el && !el.contains(topEl) && !topEl.contains(el)) {
          gReason = 'hit_test_mismatch';
          gDetail = `occluded by ${topEl.tagName || 'EL'}${topEl.id ? '#' + topEl.id : ''}`;
        }
      }
    }
    if (gReason) {
      if (fastPath === 'guard') {
        return { guardRefused: true, reason: gReason, detail: gDetail, region: gReg, ref: '@' + rk };
      }
      guardShadow = { reason: gReason, detail: gDetail, region: gReg, ref: '@' + rk };
    }
  }
  if ((sel || role || name) && !hit) return { missing: true };
  if (!hit && typing && document.activeElement && document.activeElement !== document.body && document.activeElement !== document.documentElement) {
    hit = { el: document.activeElement, ox: 0, oy: 0 };
  }
  let leftCheckbox = false;
  let needsTrustedClick = false;
  if (hit) {
    const e = hit.el;
    let r = e.getBoundingClientRect();
    const vrTop = r.top + hit.oy, vrBottom = r.bottom + hit.oy, vrLeft = r.left + hit.ox, vrRight = r.right + hit.ox;
    if (vrTop < 0 || vrBottom > innerHeight || vrLeft < 0 || vrRight > innerWidth) {
      e.scrollIntoView({ block: 'nearest', inline: 'nearest' });
      r = e.getBoundingClientRect();
    }
    rx = r.left + hit.ox; ry = r.top + hit.oy; w = r.width; h = r.height;
    const roleAttr = e.getAttribute && e.getAttribute('role');
    // Wide <li role="checkbox"> (Lexical / Notion checklists) render the toggle box via ::before on the left edge!
    if (roleAttr === 'checkbox' && r.width > 80 && !(e.querySelector && e.querySelector('input[type="checkbox"]'))) {
      leftCheckbox = true;
      needsTrustedClick = true;
      x = rx + Math.min(12, r.width * 0.15);
      y = ry + r.height / 2;
    } else {
      if (roleAttr === 'columnheader') needsTrustedClick = true;
      const p = TG.box(e) ? TG.spot(e) : { x: r.width / 2, y: r.height / 2 };
      x = rx + p.x; y = ry + p.y;
    }
  } else {
    const existing = document.getElementById('__diri_cursor');
    if (typing && existing && existing.__pos) {
      x = existing.__pos.x; y = existing.__pos.y;
    } else {
      x = nx > 1 ? nx : innerWidth * nx;
      y = ny > 1 ? ny : innerHeight * ny;
    }
  }
  let host = document.getElementById('__diri_cursor');
  if (!host) {
    // On Linux the cursor is the one drawn over windows there (linux_overlay.h): a small arrow with
    // a soft light, and nothing round the page.
    const small = /Linux/.test(navigator.platform);
    host = document.createElement('div');
    host.id = '__diri_cursor';
    host.setAttribute('aria-hidden', 'true');
    host.style.cssText = 'position:fixed;inset:0;pointer-events:none;z-index:2147483647;';
    const sh = host.attachShadow({ mode: 'closed' });
    sh.innerHTML = '<style>' +
      '@keyframes dblink{0%,100%{opacity:1}50%{opacity:.28}}' +
      '.wrap{position:fixed;inset:0;opacity:1}' +
      '.p{position:fixed;top:0;left:0;display:flex;align-items:flex-start;gap:4px;will-change:transform}' +
      '.ic{position:relative;width:18px;height:22px}' +
      '.svg,.ib,.gb{position:absolute;top:0;left:0;filter:drop-shadow(0 1px 2px rgba(0,0,0,.32));transition:transform 160ms cubic-bezier(.22,1,.36,1),opacity 160ms ease}' +
      '.svg{transform-origin:1px 1px}' +
      '.ib{opacity:0;transform:scale(.65);transform-origin:6px 10px}' +
      '.gb{opacity:0;transform:scale(.65);transform-origin:9px 9px}' +
      '.p.typing .svg,.p.grab .svg{opacity:0;transform:scale(.55)}' +
      '.p.typing .ib{opacity:1;transform:scale(1);animation:dblink 1.05s ease-in-out .22s infinite}' +
      '.p.grab .gb{opacity:1;transform:scale(1)}' +
      '.l{font:600 10.5px/1.2 -apple-system,system-ui,sans-serif;color:#fff;padding:2px 6px;border-radius:4px;margin-top:15px;white-space:nowrap}' +
      '.l:empty{display:none}' +
      '.r{position:fixed;width:28px;height:28px;margin:-14px 0 0 -14px;border-radius:50%;border:2px solid currentColor;opacity:0}' +
      '.box{position:fixed;border:1.5px solid currentColor;border-radius:5px;opacity:0}' +
      '.arc{position:fixed;inset:0;width:100vw;height:100vh;overflow:visible}' +
      // The edge light (as on driven windows in macos_cua_rim.m): a hairline and a soft glow in
      // the agent's colour, a faint red/blue split on opposite edges, and slow lumps that travel
      // round the edge and swell it. Transforms and opacity only; no layout, no pointer events.
      '.rim{position:fixed;inset:0;overflow:hidden;opacity:0;box-shadow:inset 0 0 0 1px var(--h),inset 0 0 26px 0 var(--g)}' +
      '.rim::before{content:"";position:absolute;inset:0;box-shadow:inset 1px 1px 0 0 rgba(255,72,96,.16),inset -1px -1px 0 0 rgba(72,140,255,.16)}' +
      // Each lump is drawn once per edge, lying along it, and slides past the corners off-screen,
      // so a lump at a corner lights the end of one edge and the start of the next, as native.
      // Each edge's copies are clipped at the corner diagonals so they never stack there.
      '.rim b{position:absolute;inset:0}' +
      '.rim b:nth-child(1){clip-path:polygon(0 0,100% 0,calc(100% - 40px) 40px,40px 40px)}' +
      '.rim b:nth-child(2){clip-path:polygon(100% 0,100% 100%,calc(100% - 40px) calc(100% - 40px),calc(100% - 40px) 40px)}' +
      '.rim b:nth-child(3){clip-path:polygon(0 100%,100% 100%,calc(100% - 40px) calc(100% - 40px),40px calc(100% - 40px))}' +
      '.rim b:nth-child(4){clip-path:polygon(0 0,0 100%,40px calc(100% - 40px),40px 40px)}' +
      '.rim i{position:absolute;top:0;left:0;width:var(--w);height:70px;margin:-35px 0 0 calc(var(--w) / -2);border-radius:50%;' +
      'background:radial-gradient(closest-side,var(--l) 0%,var(--l0) 100%);will-change:transform,opacity}' +
      '.rim b:nth-child(even) i{width:70px;height:var(--w);margin:calc(var(--w) / -2) 0 0 -35px}' +
      '.rim i:nth-child(1){--l:var(--c0)}.rim i:nth-child(2){--l:var(--c1)}.rim i:nth-child(3){--l:var(--c2)}' +
      '.rim i:nth-child(4){--l:var(--c0)}.rim i:nth-child(5){--l:var(--c1)}' +
      (small ? '.svg,.ib,.gb{filter:drop-shadow(0 0 3px color-mix(in srgb,currentColor 70%,transparent)) drop-shadow(0 0 9px color-mix(in srgb,currentColor 45%,transparent))}' +
        '.r{width:22px;height:22px;margin:-11px 0 0 -11px;border-width:1.5px}.l,.arc{display:none}' : '') +
      '</style>' +
      '<div class="wrap">' +
      (small ? '' : '<div class="rim">' + '<b><i></i><i></i><i></i><i></i><i></i></b>'.repeat(4) + '</div>') +
      '<div class="box"></div>' +
      '<svg class="arc"><path fill="none" stroke-width="1.5" stroke-linecap="round" opacity="0"/></svg>' +
      '<div class="r"></div>' +
      '<div class="p"><span class="ic">' + (small
        ? '<svg class="svg" width="18" height="18" viewBox="0 0 18 18" stroke-linejoin="round"><path d="M2.1 2.1l4.5 12.8L9 9l5.9-2.4z" fill="#fff" stroke="#fff" stroke-width="4.4"/><path d="M2.1 2.1l4.5 12.8L9 9l5.9-2.4z" fill="currentColor" stroke="currentColor" stroke-width="2.4"/></svg>'
        : '<svg class="svg" width="16" height="22" viewBox="0 0 16 22"><path d="M1 1v17l4.2-3.8L8 20.6l2.7-1.2L8 13.2h5.6L1 1z" fill="currentColor" stroke="#fff" stroke-width="1.4" stroke-linejoin="round"/></svg>') + '<svg class="ib" width="12" height="20" viewBox="0 0 12 20"><path d="M1.5 1.5h9v1.8H6.9v13.4h3.6v1.8h-9v-1.8h3.6V3.3H1.5V1.5z" fill="currentColor" stroke="#fff" stroke-width="1.2" stroke-linejoin="round"/></svg><svg class="gb" width="18" height="18" viewBox="0 0 18 18"><path d="M4.6 8.2V5.3a1.25 1.25 0 0 1 2.5 0v1.6h.3V4.5a1.25 1.25 0 0 1 2.5 0v2.4h.3V5.1a1.25 1.25 0 0 1 2.5 0v2.1h.3V6.3a1.15 1.15 0 0 1 2.3 0v4.9c0 3-2 5.2-5 5.2H7.9c-2.2 0-3.7-1.3-4.6-3.3l-1.5-3.2a1.15 1.15 0 0 1 2-1.1l.8 1.2V8.2z" fill="currentColor" stroke="#fff" stroke-width="1.35" stroke-linejoin="round"/></svg></span><span class="l"></span></div>' +
      '</div>';
    host.__sh = sh;
    host.__pos = null;
    document.documentElement.appendChild(host);
  }
  const sh = host.__sh;
  if (sh) {
    const wrap = sh.querySelector('.wrap'), p = sh.querySelector('.p'), svg = sh.querySelector('.svg');
    const l = sh.querySelector('.l'), ring = sh.querySelector('.r'), box = sh.querySelector('.box'), arcPath = sh.querySelector('.arc path');
    const col = '#' + (/^[0-9a-f]{6}$/i.test(tint || '') ? tint : '059669');
    const reduce = matchMedia('(prefers-reduced-motion: reduce)').matches;
    p.style.color = col; l.style.background = col; l.textContent = who || '';
    const rim = sh.querySelector('.rim');
    if (rim) {
      // The agent's colour and two neighbours in Oklab (a little hue either way), as native.
      const lin = (c) => (c <= 0.04045 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4));
      const gam = (c) => Math.round(255 * Math.min(1, Math.max(0, c <= 0.0031308 ? 12.92 * c : 1.055 * Math.pow(c, 1 / 2.4) - 0.055)));
      const hex = col.slice(1), r0 = lin(parseInt(hex.slice(0, 2), 16) / 255), g0 = lin(parseInt(hex.slice(2, 4), 16) / 255), b0 = lin(parseInt(hex.slice(4, 6), 16) / 255);
      const lc = Math.cbrt(0.4122214708 * r0 + 0.5363325363 * g0 + 0.0514459929 * b0);
      const mc = Math.cbrt(0.2119034982 * r0 + 0.6806995451 * g0 + 0.1073969566 * b0);
      const sc = Math.cbrt(0.0883024619 * r0 + 0.2817188376 * g0 + 0.6299787005 * b0);
      const L0 = 0.2104542553 * lc + 0.7936177850 * mc - 0.0040720468 * sc;
      const A0 = 1.9779984951 * lc - 2.4285922050 * mc + 0.4505937099 * sc;
      const B0 = 0.0259040371 * lc + 0.7827717662 * mc - 0.8086757660 * sc;
      const bg = getComputedStyle(document.body || document.documentElement).backgroundColor.match(/[\d.]+/g) || [];
      const dark = bg.length >= 3 && (bg.length < 4 || +bg[3] > 0.5) ? (0.2126 * bg[0] + 0.7152 * bg[1] + 0.0722 * bg[2]) / 255 < 0.4 : matchMedia('(prefers-color-scheme: dark)').matches;
      const C = Math.max(Math.hypot(A0, B0), 0.09), H = Math.atan2(B0, A0);
      const L = dark ? Math.min(Math.max(L0, 0.68), 0.82) : Math.min(Math.max(L0, 0.5), 0.64);
      const rgb = (dl, dh, dc, a) => {
        const l = Math.min(L + dl, 0.9), aa = C * dc * Math.cos(H + dh), bb = C * dc * Math.sin(H + dh);
        const l3 = (l + 0.3963377774 * aa + 0.2158037573 * bb) ** 3, m3 = (l - 0.1055613458 * aa - 0.0638541728 * bb) ** 3, s3 = (l - 0.0894841775 * aa - 1.2914855480 * bb) ** 3;
        return `rgba(${gam(4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3)},${gam(-1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3)},${gam(-0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3)},${a})`;
      };
      const st = rim.style;
      st.setProperty('--h', rgb(0, 0, 1, dark ? 0.7 : 0.62));
      st.setProperty('--g', rgb(0, 0, 1, dark ? 0.3 : 0.34));
      st.setProperty('--c0', rgb(0, 0, 1, dark ? 0.42 : 0.46));
      st.setProperty('--c1', rgb(0.05, 0.32, 0.95, dark ? 0.36 : 0.4));
      st.setProperty('--c2', rgb(0.09, -0.26, 0.85, dark ? 0.32 : 0.36));
      st.setProperty('--l0', rgb(0, 0, 1, 0));
      if (!rim.__on) { // arrives once per hold, then stays until the agent lets go
        rim.__on = true;
        rim.animate([{ opacity: 0 }, { opacity: 1 }], { duration: reduce ? 200 : 600, easing: 'cubic-bezier(.22,1,.36,1)', fill: 'forwards' });
        // A lump goes round clockwise from the top-left corner. The copy on each edge follows it
        // along that edge and on past both corners, and is hidden only while wholly off-screen.
        const track = (side, half) => {
          const W = innerWidth, H = innerHeight, P = 2 * (W + H);
          const [s0, L, at] = [[0, W, (u) => [u, 0]], [W, H, (u) => [W, u]], [W + H, W, (u) => [W - u, H]], [2 * W + H, H, (u) => [0, H - u]]][side];
          const X = Math.max(0, Math.min(half, (P - L) / 2 - 1)), span = L + 2 * X, enter = (((s0 - X) % P) + P) % P;
          const key = (g, before) => {
            let s = (((g * P - enter) % P) + P) % P;
            if (before && s < 1e-6) s = P;
            const shown = before ? s <= span + 1e-6 : s < span - 1e-6;
            const [x, y] = at(shown ? s - X : L + X);
            return { offset: g, transform: `translate(${x}px,${y}px)`, opacity: shown ? 1 : 0 };
          };
          const out = [];
          for (const g of [0, enter / P, ((enter + span) % P) / P, 1].sort((a, b) => a - b)) {
            if (g > 0) out.push(key(g, true));
            if (g < 1) out.push(key(g, false));
          }
          return out;
        };
        const widths = [420, 300, 520, 260, 360];
        rim.__lumps = [...rim.querySelectorAll('i')].map((el, n) => {
          const side = n / 5 | 0, i = n % 5, dur = [64000, 52000, 78000, 58000, 70000][i], back = i % 2 === 1;
          el.style.setProperty('--w', widths[i] + 'px');
          const a = el.animate(track(side, widths[i] / 2), { duration: dur, iterations: Infinity, direction: back ? 'reverse' : 'normal' });
          a.currentTime = dur * ((i * 0.618 + (who || '').length * 0.137) % 1); // where each starts, per agent
          a.__track = () => a.effect.setKeyframes(track(side, widths[i] / 2));
          if (reduce) a.pause();
          return a;
        });
        const fit = () => (rim.isConnected ? rim.__lumps.forEach((a) => a.__track()) : removeEventListener('resize', fit));
        addEventListener('resize', fit);
      }
      // Moves while the agent acts; after 8 s without an action it rests where it is.
      if (!reduce) {
        rim.__lumps.forEach((a) => a.play());
        const keep = rim.animate([{}, {}], { duration: 8000 });
        rim.__keep = keep;
        keep.finished.then(() => { if (rim.__keep === keep) rim.__lumps.forEach((a) => a.pause()); }).catch(() => {});
      }
    }
    const prev = host.__pos || (prevPos && typeof prevPos.x === 'number' ? prevPos : null);
    host.__pos = { x, y };

    // Pure-CSS persistent visibility across multi-minute LLM thinking gaps (fades only after 180 s idle, 0 JS timers).
    host.__releasing = null;
    wrap.getAnimations().forEach((a) => a.cancel());
    wrap.animate([{ opacity: 1, offset: 0 }, { opacity: 1, offset: 0.995 }, { opacity: 0, offset: 1 }], { duration: 180000, fill: 'forwards' });

    let dur = 0;
    if (!prev || reduce) {
      p.style.transform = `translate(${Math.round(x)}px,${Math.round(y)}px)`;
    } else {
      const dx = x - prev.x, dy = y - prev.y, d = Math.hypot(dx, dy);
      if (d < 4) {
        p.style.transform = `translate(${Math.round(x)}px,${Math.round(y)}px)`;
      } else {
        dur = Math.max(140, Math.min(320, Math.round(120 + 50 * Math.log2(d / 24 + 1))));
        const ux = dx / d, uy = dy / d;
        const nxv = -uy, nyv = ux;
        const side = nyv > 0.15 ? -1 : 1; // bow upward in y-down viewport
        const bow = Math.min(d * 0.16, 84) * side;
        const c1x = prev.x + ux * d * 0.26 + nxv * bow, c1y = prev.y + uy * d * 0.26 + nyv * bow;
        const c2x = x - ux * d * 0.22 + nxv * bow * 0.72, c2y = y - uy * d * 0.22 + nyv * bow * 0.72;
        const frames = [];
        for (let i = 0; i <= 20; i++) {
          const t = i / 20;
          const s = t * t * t * (10 + t * (-15 + 6 * t)); // MinJerk
          const inv = 1 - s;
          const px = inv * inv * inv * prev.x + 3 * inv * inv * s * c1x + 3 * inv * s * s * c2x + s * s * s * x;
          const py = inv * inv * inv * prev.y + 3 * inv * inv * s * c1y + 3 * inv * s * s * c2y + s * s * s * y;
          frames.push({ transform: `translate(${px.toFixed(1)}px,${py.toFixed(1)}px)` });
        }
        p.getAnimations().forEach((a) => a.cancel());
        p.animate(frames, { duration: dur, fill: 'forwards' });
        p.style.transform = `translate(${Math.round(x)}px,${Math.round(y)}px)`;

        if (d > 28) {
          arcPath.setAttribute('d', `M${prev.x.toFixed(1)},${prev.y.toFixed(1)} C${c1x.toFixed(1)},${c1y.toFixed(1)} ${c2x.toFixed(1)},${c2y.toFixed(1)} ${x.toFixed(1)},${y.toFixed(1)}`);
          arcPath.setAttribute('stroke', col);
          arcPath.getAnimations().forEach((a) => a.cancel());
          arcPath.animate([{ opacity: 0.34 }, { opacity: 0 }], { duration: dur + 180, easing: 'ease-out', fill: 'forwards' });
        }
      }
    }
    const morphDelay = (mode === 'typing' && !reduce) ? Math.round(dur * 0.70) : 0;
    for (const ic of sh.querySelectorAll('.svg,.ib,.gb')) ic.style.transitionDelay = morphDelay + 'ms';
    p.classList.toggle('typing', mode === 'typing');
    p.classList.toggle('grab', mode === 'grab');
    if (click) {
      const hitDelay = Math.round(dur * 0.9);
      if (!reduce) {
        svg.animate([{ transform: 'scale(1)' }, { transform: 'scale(0.88)', offset: 0.35 }, { transform: 'scale(1)' }], { duration: 200, delay: hitDelay });
      }
      ring.style.color = col; ring.style.left = x + 'px'; ring.style.top = y + 'px';
      ring.animate([{ opacity: 0.85, transform: 'scale(.3)' }, { opacity: 0, transform: 'scale(1.38)' }], { duration: 300, delay: hitDelay, easing: 'ease-out' });
    }
    if (hit && w > 2 && h > 2) {
      box.style.color = col; box.style.left = (rx - 2) + 'px'; box.style.top = (ry - 2) + 'px';
      box.style.width = (w + 4) + 'px'; box.style.height = (h + 4) + 'px';
      box.animate([{ opacity: 0.7 }, { opacity: 0 }], { duration: 600, easing: 'ease-in' });
    }
  }
  let resolvedSel = sel || '';
  if (hit && hit.el && !resolvedSel) {
    let id = hit.el.getAttribute && hit.el.getAttribute('data-diri-ref');
    if (!id) {
      window.__diriRefN = (window.__diriRefN || 0) + 1;
      id = 'e' + window.__diriRefN;
      try { hit.el.setAttribute('data-diri-ref', id); } catch {}
    }
    resolvedSel = `[data-diri-ref="${id}"]`;
  }
  const outCur = { x, y, w, h, vw: innerWidth, vh: innerHeight, sel: resolvedSel, leftCheckbox, needsTrustedClick };
  if (guardShadow) outCur.guardShadow = guardShadow;
  return outCur;
}

// The agent let go of this tab: the cursor and the edge light fade out together, then go.
function pageRelease() {
  const host = document.getElementById('__diri_cursor');
  if (!host) return { released: false };
  const wrap = host.__sh && host.__sh.querySelector('.wrap');
  if (!wrap || matchMedia('(prefers-reduced-motion: reduce)').matches) { host.remove(); return { released: true }; }
  wrap.getAnimations().forEach((a) => a.cancel());
  const fade = wrap.animate([{ opacity: 1 }, { opacity: 0 }], { duration: 700, easing: 'ease-in-out', fill: 'forwards' });
  fade.finished.then(() => { if (wrap.isConnected && host.__releasing === fade) host.remove(); }).catch(() => {});
  host.__releasing = fade;
  return { released: true };
}

// One step in the page with synthetic DOM events. Returns {} (or {copied}) or {err}.
function pageStep(step, sel) {
  const INTER = 'a[href],button,input:not([type=hidden]),select,textarea,summary,[role=button],[role=link],[role=tab],[role=checkbox],[role=radio],[role=menuitem],[role=option],[role=switch],[role=combobox],[role=textbox],[role=searchbox],[role=gridcell],[role=columnheader],[aria-checked],[contenteditable=""],[contenteditable=true]';
  const TG = window.__diriTG;
  if (!TG) return 'no-controls';
  const clean = (s) => (s || '').replace(/\s+/g, ' ').trim();
  const kind = (el) => {
    const r = el.getAttribute && el.getAttribute('role');
    if (r) return r;
    const t = el.tagName;
    if (t === 'A') return 'link';
    if (t === 'BUTTON' || t === 'SUMMARY') return 'button';
    if (t === 'SELECT') return 'select';
    if (t === 'TEXTAREA') return 'textbox';
    if (t === 'INPUT') {
      const ty = (el.type || 'text').toLowerCase();
      if (ty === 'checkbox' || ty === 'radio') return ty;
      if (/^(submit|button|reset|image)$/.test(ty)) return 'button';
      if (ty === 'search') return 'searchbox';
      return 'textbox';
    }
    if (el.hasAttribute('aria-checked')) return 'checkbox';
    return el.isContentEditable ? 'textbox' : 'el';
  };
  const elLabel = (el) => {
    let s = (el.getAttribute && el.getAttribute('aria-label')) || '';
    if (!s && el.labels && el.labels.length) s = el.labels[0].innerText;
    if (!s && el.tagName !== 'INPUT' && el.tagName !== 'TEXTAREA' && el.tagName !== 'SELECT') s = el.innerText || el.textContent;
    if (!s && el.getAttribute) s = el.getAttribute('placeholder') || el.getAttribute('title') || el.getAttribute('alt') || '';
    if (!clean(s) && el.matches && el.matches(TG.ANY)) s = TG.near(el);
    return clean(s);
  };
  const findDeep = (root, s, doc, win) => {
    if (!root || !s) return null;
    const direct = root.querySelector ? root.querySelector(s) : null;
    if (direct) return { el: direct, doc, win };
    const all = root.querySelectorAll ? root.querySelectorAll('*') : [];
    for (const el of all) {
      if (el.shadowRoot) {
        const hit = findDeep(el.shadowRoot, s, doc, win);
        if (hit) return hit;
      }
      if (el.tagName === 'IFRAME') {
        try {
          if (el.contentDocument) {
            const hit = findDeep(el.contentDocument, s, el.contentDocument, el.contentWindow || win);
            if (hit) return hit;
          }
        } catch {}
      }
    }
    return null;
  };
  const isShown = (el) => {
    if (!el || el.id === '__diri_cursor' || el.id === '__diri_som') return false;
    if (el.checkVisibility) { try { return el.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true }); } catch {} }
    const w = (el.ownerDocument && el.ownerDocument.defaultView) || window;
    const cs = w.getComputedStyle ? w.getComputedStyle(el) : null;
    if (cs && (cs.display === 'none' || cs.visibility === 'hidden' || cs.opacity === '0')) return false;
    const r = el.getBoundingClientRect();
    return r.width > 0 && r.height > 0;
  };
  const findSemantic = (wantRole, wantName, wantNth, includeDropzones) => {
    const rl = String(wantRole || '').trim().toLowerCase();
    const nl = String(wantName || '').trim().toLowerCase();
    const roleMatch = (k) => {
      if (!rl) return true;
      if (k === rl) return true;
      if ((rl === 'input' || rl === 'textfield' || rl === 'textarea') && (k === 'textbox' || k === 'searchbox' || k === 'combobox')) return true;
      if ((rl === 'select' || rl === 'dropdown') && (k === 'select' || k === 'combobox')) return true;
      if (rl === 'btn' && k === 'button') return true;
      if (rl === 'check' && (k === 'checkbox' || k === 'radio' || k === 'switch')) return true;
      if ((rl === 'cell' || rl === 'gridcell') && (k === 'gridcell' || k === 'cell')) return true;
      if ((rl === 'colheader' || rl === 'columnheader') && k === 'columnheader') return true;
      return false;
    };
    const inM = (el) => !!(el.closest && el.closest('[role=dialog],[aria-modal=true],dialog[open],[role=listbox],[role=menu]'));
    const hasModal = !![...document.querySelectorAll('[role=dialog],[aria-modal=true],dialog[open]')].find(isShown);
    const qSel = includeDropzones ? (INTER + ',[draggable=true],[role=region],[data-col],[data-card],[data-droppable]') : INTER;
    const exact = [], partial = [], cands = [];
    const scan = (root, doc, win) => {
      if (!root) return;
      const list = root.querySelectorAll ? root.querySelectorAll(qSel) : [];
      for (const c of list) {
        const box = c.matches(TG.BOX);
        const el = isShown(c) ? c : (box ? TG.stand(c) : null);
        if (!el) continue;
        if (!roleMatch(kind(c))) continue;
        const lbl = (elLabel(c) || (c.dataset && c.dataset.col) || '').toLowerCase();
        const id = box ? (c.getAttribute('name') || c.id || '').toLowerCase() : '';
        const m = hasModal && inM(el) ? 1 : 0;
        if (!nl || lbl === nl || id === nl) exact.push({ el, doc, win, m });
        else if (lbl.includes(nl) || id.includes(nl)) partial.push({ el, doc, win, m });
        else if (nl.length >= 3 && lbl.length >= 2) cands.push({ el, doc, win, l: lbl, m });
      }
      const all = root.querySelectorAll ? root.querySelectorAll('*') : [];
      for (const el of all) {
        if (el.shadowRoot) scan(el.shadowRoot, doc, win);
        if (el.tagName === 'IFRAME') {
          try { if (el.contentDocument) scan(el.contentDocument, el.contentDocument, el.contentWindow || win); } catch {}
        }
      }
    };
    scan(document, document, window);
    const prio = (a) => a.filter((x) => x.m).concat(a.filter((x) => !x.m));
    const exL = prio(exact), paL = prio(partial);
    const list = exL.length > (wantNth || 0) ? exL : exL.concat(paL);
    if (list[wantNth || 0]) return { el: list[wantNth || 0].el, doc: list[wantNth || 0].doc, win: list[wantNth || 0].win };
    if (nl.length >= 3 && cands.length > 0 && !(wantNth || 0)) {
      const toks = nl.split(/[^a-z0-9]+/).filter((t) => t.length >= 2);
      const nums = nl.match(/\d+/g) || [];
      if (toks.length > 0) {
        // "Forums Setup" is a heading here, not a loose way to write the "Forums" link.
        if ([...document.querySelectorAll('h1,h2,h3,h4,h5,h6,p,span,div,td,li,legend,label')].some((x) => x.childElementCount < 3 && isShown(x) && clean(x.textContent).toLowerCase() === nl)) return null;
        let best = null, bestSc = 0;
        for (const c of cands) {
          if (nums.length > 0) {
            const ln = c.l.match(/\d+/g) || [];
            if (!nums.every((nm) => ln.includes(nm))) continue;
          }
          const lt = c.l.split(/[^a-z0-9]+/).filter((t) => t.length >= 2);
          if (!lt.length) continue;
          let hit = 0;
          for (const wt of toks) {
            if (lt.some((ct) => ct === wt || (wt.length >= 4 && ct.length >= 4 && (ct.startsWith(wt.slice(0, 4)) || wt.startsWith(ct.slice(0, 4)))))) hit++;
          }
          const raw = hit / toks.length;
          const sc = raw + (c.m ? 0.25 : 0);
          if (raw >= 0.5 && sc > bestSc) { bestSc = sc; best = c; }
        }
        if (best) return { el: best.el, doc: best.doc, win: best.win };
      }
    }
    return null;
  };
  const deepActive = () => {
    let doc = document, win = window;
    let cur = doc.activeElement;
    for (let guard = 0; guard < 8 && cur; guard++) {
      if (cur.shadowRoot && cur.shadowRoot.activeElement) {
        cur = cur.shadowRoot.activeElement;
        continue;
      }
      if (cur.tagName === 'IFRAME') {
        try {
          if (cur.contentDocument && cur.contentDocument.activeElement) {
            doc = cur.contentDocument;
            win = cur.contentWindow || win;
            cur = doc.activeElement;
            continue;
          }
        } catch {}
      }
      break;
    }
    return { el: cur || doc.body, doc, win };
  };
  let found = null;
  if (sel) found = findDeep(document, sel, document, window);
  else if ((step.role || step.name) && step.op !== 'text' && step.op !== 'wait' && step.op !== 'key' && step.op !== 'press') {
    found = findSemantic(step.role, step.name, step.nth || 0);
  }
  if ((sel || ((step.role || step.name) && step.op !== 'text' && step.op !== 'wait' && step.op !== 'key' && step.op !== 'press')) && !found) {
    return { err: 'missing' };
  }
  const activeCtx = found ? null : deepActive();
  const e = found ? found.el : null;
  const doc = found ? found.doc : activeCtx.doc;
  const win = found ? found.win : activeCtx.win;
  const fire = (t, type, init, Ctor) => t.dispatchEvent(new Ctor(type, Object.assign({ bubbles: true, cancelable: true, composed: true }, init)));
  const keyInfo = (k) => {
    const map = { enter: ['Enter', 'Enter', 13], return: ['Enter', 'Enter', 13], tab: ['Tab', 'Tab', 9], escape: ['Escape', 'Escape', 27], esc: ['Escape', 'Escape', 27], backspace: ['Backspace', 'Backspace', 8], delete: ['Delete', 'Delete', 46], space: [' ', 'Space', 32], arrowdown: ['ArrowDown', 'ArrowDown', 40], down: ['ArrowDown', 'ArrowDown', 40], arrowup: ['ArrowUp', 'ArrowUp', 38], up: ['ArrowUp', 'ArrowUp', 38], arrowleft: ['ArrowLeft', 'ArrowLeft', 37], left: ['ArrowLeft', 'ArrowLeft', 37], arrowright: ['ArrowRight', 'ArrowRight', 39], right: ['ArrowRight', 'ArrowRight', 39], pagedown: ['PageDown', 'PageDown', 34], pageup: ['PageUp', 'PageUp', 33], home: ['Home', 'Home', 36], end: ['End', 'End', 35] };
    const m = map[String(k).toLowerCase()];
    if (m) return { key: m[0], code: m[1], keyCode: m[2] };
    return { key: k, code: k.length === 1 ? 'Key' + k.toUpperCase() : k, keyCode: k.length === 1 ? k.toUpperCase().charCodeAt(0) : 0 };
  };
  const setValue = (el, v) => {
    const proto = el.tagName === 'TEXTAREA' ? (win.HTMLTextAreaElement || HTMLTextAreaElement).prototype : (win.HTMLInputElement || HTMLInputElement).prototype;
    const d = Object.getOwnPropertyDescriptor(proto, 'value');
    if (d && d.set) d.set.call(el, v); else el.value = v;
  };
  const fillMode = (st) => {
    const m = String((st && st.mode) || '').trim().toLowerCase();
    if (m === 'replace' || m === 'overwrite') return 'replace';
    if (m === 'insert' || m === 'caret' || m === 'cursor') return 'insert';
    if (m === 'start' || m === 'prepend' || m === 'beginning') return 'start';
    if (m === 'end' || m === 'append') return 'end';
    return st && st.op === 'type' ? 'insert' : 'replace';
  };
  const PRESERVED_SEL = [
    '.gmail_signature_prefix',
    '.gmail_signature',
    '[data-smartmail="gmail_signature"]',
    '.gmail_quote',
    '.gmail_extra',
    '.gmail_attr',
    'blockquote.gmail_quote',
    'blockquote[type="cite"]',
    '#AppleMailSignature',
    '#Signature',
    '#divRplyFwdMsg',
    '.protonmail_signature_block',
    '.protonmail_quote',
    '[data-signature]',
    '[data-testid*="signature" i]',
    '[class*="email-signature" i]',
    '[class*="mail-signature" i]',
  ].join(',');
  const isSigSepNode = (n) => {
    if (!n) return false;
    if (n.nodeType === 3) {
      const s = (n.data || '').replace(/\u00a0/g, ' ').trim();
      return s === '' || s === '--';
    }
    if (n.nodeType === 1) {
      if (n.tagName === 'BR') return n.getAttribute('clear') === 'all';
      if (n.matches && n.matches('.gmail_signature_prefix')) return true;
      const s = (n.textContent || '').replace(/\u00a0/g, ' ').trim();
      if (s === '--' && !n.querySelector('img,a,input,textarea')) return true;
    }
    return false;
  };
  const findPreservedBoundary = (el) => {
    if (!el || !el.querySelector) return null;
    const hit = el.querySelector(PRESERVED_SEL);
    if (!hit || hit === el) return null;
    let b = hit;
    while (b.parentNode && b.parentNode !== el) {
      let hasDraftBefore = false;
      for (let prev = b.previousSibling; prev; prev = prev.previousSibling) {
        if (!isSigSepNode(prev) && !(prev.nodeType === 1 && prev.tagName === 'BR')) {
          hasDraftBefore = true;
          break;
        }
      }
      if (hasDraftBefore) break;
      b = b.parentNode;
    }
    while (b.previousSibling && isSigSepNode(b.previousSibling)) {
      b = b.previousSibling;
    }
    return b;
  };
  const isNodeBeforeBoundary = (node, boundary) => {
    if (!node || !boundary) return true;
    if (node === boundary || (boundary.contains && boundary.contains(node))) return false;
    const pos = node.compareDocumentPosition(boundary);
    return !!(pos & 4); // boundary follows node
  };
  const ensureEditableBefore = (el, d, boundary, atStart) => {
    const slot = d.createElement('div');
    slot.appendChild(d.createElement('br'));
    if (atStart) {
      el.insertBefore(slot, el.firstChild || boundary);
    } else {
      boundary.parentNode.insertBefore(slot, boundary);
    }
    return slot;
  };
  const prepareContentEditable = (el, d, w, mode, isClear) => {
    const activeInside = d.activeElement === el || (d.activeElement && el.contains(d.activeElement));
    if (!activeInside) el.focus({ preventScroll: true });
    const s = w.getSelection();
    if (!s) return { preserved: false };
    const boundary = findPreservedBoundary(el);
    if (!boundary) {
      if (mode === 'replace' || isClear) {
        d.execCommand('selectAll');
        return { preserved: false };
      }
      if (mode === 'insert' && s.rangeCount > 0 && s.anchorNode && el.contains(s.anchorNode)) return { preserved: false };
      const r = d.createRange();
      // Place caret inside the first/last leaf text node so Lexical/Slate/ProseMirror accept the selection.
      const tw = d.createTreeWalker(el, NodeFilter.SHOW_TEXT);
      let firstTxt = null, lastTxt = null, nd;
      while ((nd = tw.nextNode())) { if ((nd.data || '').length) { if (!firstTxt) firstTxt = nd; lastTxt = nd; } }
      if (mode === 'start' && firstTxt) { r.setStart(firstTxt, 0); r.collapse(true); }
      else if (mode === 'end' && lastTxt) { r.setStart(lastTxt, lastTxt.data.length); r.collapse(true); }
      else { r.selectNodeContents(el); r.collapse(mode === 'start'); }
      s.removeAllRanges();
      s.addRange(r);
      return { preserved: false };
    }
    // Preserved signature / quoted reply detected inside contenteditable!
    if (mode === 'replace' || isClear) {
      const del = d.createRange();
      del.setStart(el, 0);
      del.setEndBefore(boundary);
      del.deleteContents();
      const slot = d.createElement('div');
      slot.appendChild(d.createElement('br'));
      boundary.parentNode.insertBefore(slot, boundary);
      // Add one clean blank line before signature/quote when boundary doesn't already start with <br clear="all">.
      if (!(boundary.nodeType === 1 && boundary.tagName === 'BR')) {
        const gap = d.createElement('div');
        gap.setAttribute('data-diri-sig-gap', '1');
        gap.appendChild(d.createElement('br'));
        boundary.parentNode.insertBefore(gap, boundary);
      }
      const r = d.createRange();
      r.setStart(slot, 0);
      r.collapse(true);
      s.removeAllRanges();
      s.addRange(r);
      return { preserved: true };
    }
    if (mode === 'insert' && s.rangeCount > 0 && s.anchorNode && el.contains(s.anchorNode) && isNodeBeforeBoundary(s.anchorNode, boundary)) {
      return { preserved: true };
    }
    if (mode === 'start') {
      const first = el.firstChild;
      const r = d.createRange();
      if (first && first !== boundary && isNodeBeforeBoundary(first, boundary)) {
        r.setStart(first, 0);
      } else {
        const slot = ensureEditableBefore(el, d, boundary, true);
        r.setStart(slot, 0);
      }
      r.collapse(true);
      s.removeAllRanges();
      s.addRange(r);
      return { preserved: true };
    }
    // mode === 'end' or fallback for 'insert' when caret was inside/after signature:
    // place caret at the end of the draft content strictly ABOVE boundary.
    let anchor = boundary.previousSibling;
    while (anchor && anchor.nodeType === 1 && anchor.getAttribute && anchor.getAttribute('data-diri-sig-gap') === '1') {
      anchor = anchor.previousSibling;
    }
    const r = d.createRange();
    if (anchor && isNodeBeforeBoundary(anchor, boundary)) {
      if (anchor.nodeType === 3) {
        r.setStart(anchor, anchor.data.length);
      } else {
        r.selectNodeContents(anchor);
        r.collapse(false);
      }
    } else {
      const slot = ensureEditableBefore(el, d, boundary, false);
      r.setStart(slot, 0);
    }
    r.collapse(true);
    s.removeAllRanges();
    s.addRange(r);
    return { preserved: true };
  };
  const placeCaret = (el, mode) => {
    if (!el) return;
    if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') {
      if (doc.activeElement !== el) el.focus({ preventScroll: true });
      const n = el.value.length;
      if (mode === 'start') { try { el.setSelectionRange(0, 0); } catch {} }
      else if (mode === 'end') { try { el.setSelectionRange(n, n); } catch {} }
      return;
    }
    if (el.isContentEditable) {
      prepareContentEditable(el, doc, win, mode, false);
    }
  };
  const insert = (el, text, inputType = 'insertText') => {
    if (!text) return;
    if (el && (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA')) {
      const s = el.selectionStart ?? el.value.length, en = el.selectionEnd ?? el.value.length;
      fire(el, 'beforeinput', { inputType, data: text }, InputEvent);
      setValue(el, el.value.slice(0, s) + text + el.value.slice(en));
      try { el.setSelectionRange(s + text.length, s + text.length); } catch {}
      fire(el, 'input', { inputType, data: text }, InputEvent);
      return;
    }
    // For multi-line contenteditable inserts (Slack/Discord/chat composers), insert line-by-line
    // with Shift+Enter / insertLineBreak between lines so Enter-to-send listeners never fire mid-message.
    if (el && el.isContentEditable && text.includes('\n')) {
      const lines = text.split('\n');
      for (let i = 0; i < lines.length; i++) {
        if (lines[i]) {
          const ok = typeof doc.execCommand === 'function' && doc.execCommand('insertText', false, lines[i]);
          if (!ok) {
            const s = win.getSelection();
            if (s && s.rangeCount > 0) {
              const r = s.getRangeAt(0);
              r.deleteContents();
              const tn = doc.createTextNode(lines[i]);
              r.insertNode(tn);
              r.setStartAfter(tn);
              r.collapse(true);
              s.removeAllRanges();
              s.addRange(r);
              fire(el, 'input', { inputType, data: lines[i] }, InputEvent);
            }
          }
        }
        if (i + 1 < lines.length) {
          const shiftInit = { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, shiftKey: true };
          const go = fire(el, 'keydown', shiftInit, KeyboardEvent);
          if (go) {
            const okBr = typeof doc.execCommand === 'function' && (doc.execCommand('insertLineBreak') || doc.execCommand('insertHTML', false, '<br>'));
            if (!okBr) {
              const s = win.getSelection();
              if (s && s.rangeCount > 0) {
                const r = s.getRangeAt(0);
                const br = doc.createElement('br');
                r.insertNode(br);
                r.setStartAfter(br);
                r.collapse(true);
                s.removeAllRanges();
                s.addRange(r);
              }
            }
          }
          fire(el, 'keyup', shiftInit, KeyboardEvent);
        }
      }
      return;
    }
    const ok = typeof doc.execCommand === 'function' && doc.execCommand('insertText', false, text);
    if (!ok && el && el.isContentEditable) {
      const s = win.getSelection();
      if (s && s.rangeCount > 0) {
        const r = s.getRangeAt(0);
        r.deleteContents();
        const tn = doc.createTextNode(text);
        r.insertNode(tn);
        r.setStartAfter(tn);
        r.collapse(true);
        s.removeAllRanges();
        s.addRange(r);
        fire(el, 'input', { inputType, data: text }, InputEvent);
      }
    }
  };
  const doPaste = (t, clipText, clipHtml, plainOnly) => {
    const text = clipText || '';
    const html = plainOnly ? '' : (clipHtml || '');
    if (!text && !html) return false;
    let prevented = false;
    try {
      const dt = typeof DataTransfer === 'function' ? new DataTransfer() : null;
      if (dt) {
        if (text) dt.setData('text/plain', text);
        if (html) dt.setData('text/html', html);
      }
      const ev = new ClipboardEvent('paste', { bubbles: true, cancelable: true, composed: true, clipboardData: dt });
      prevented = !t.dispatchEvent(ev);
    } catch {}
    if (prevented) return true;
    if (t && (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA')) {
      insert(t, text, 'insertFromPaste');
      fire(t, 'change', {}, Event);
      return true;
    }
    if (t && t.isContentEditable) {
      placeCaret(t, 'insert');
      if (html && typeof doc.execCommand === 'function' && doc.execCommand('insertHTML', false, html)) {
        return true;
      }
      insert(t, text, 'insertFromPaste');
      return true;
    }
    return false;
  };
  const doCopyOrCut = (t, isCut) => {
    let copied = '';
    if (t && (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA')) {
      const s = t.selectionStart ?? 0, en = t.selectionEnd ?? 0;
      if (en > s) copied = t.value.slice(s, en);
    } else {
      const selObj = win.getSelection && win.getSelection();
      copied = selObj ? selObj.toString() : '';
    }
    let prevented = false;
    try {
      const dt = typeof DataTransfer === 'function' ? new DataTransfer() : null;
      if (dt && copied) dt.setData('text/plain', copied);
      const ev = new ClipboardEvent(isCut ? 'cut' : 'copy', { bubbles: true, cancelable: true, composed: true, clipboardData: dt });
      prevented = !t.dispatchEvent(ev);
      if (dt && dt.getData('text/plain')) copied = dt.getData('text/plain');
    } catch {}
    if (isCut && !prevented) {
      if (t && (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA')) {
        const s = t.selectionStart ?? 0, en = t.selectionEnd ?? 0;
        if (en > s) {
          setValue(t, t.value.slice(0, s) + t.value.slice(en));
          try { t.setSelectionRange(s, s); } catch {}
          fire(t, 'input', { inputType: 'deleteByCut' }, InputEvent);
          fire(t, 'change', {}, Event);
        }
      } else if (t && t.isContentEditable && typeof doc.execCommand === 'function') {
        doc.execCommand('delete');
      }
    }
    return copied;
  };
  const moveInputCaret = (t, key, mods) => {
    const v = t.value || '';
    const n = v.length;
    const s = t.selectionStart ?? n;
    const en = t.selectionEnd ?? n;
    const shift = !!(mods & 1), alt = !!(mods & 4), cmd = !!(mods & 8), ctrl = !!(mods & 2);
    const dir = t.selectionDirection === 'backward' ? 'backward' : 'forward';
    const anchor = dir === 'backward' ? en : s;
    let head = dir === 'backward' ? s : en;
    const lineStart = (pos) => { const nl = v.lastIndexOf('\n', Math.max(0, pos - 1)); return nl < 0 ? 0 : nl + 1; };
    const lineEnd = (pos) => { const nl = v.indexOf('\n', pos); return nl < 0 ? n : nl; };
    const prevWord = (pos) => {
      let i = pos;
      while (i > 0 && /\s/.test(v[i - 1])) i--;
      while (i > 0 && !/\s/.test(v[i - 1])) i--;
      return i;
    };
    const nextWord = (pos) => {
      let i = pos;
      while (i < n && !/\s/.test(v[i])) i++;
      while (i < n && /\s/.test(v[i])) i++;
      return i;
    };
    let next = head;
    if (key === 'Home') next = (cmd || ctrl) ? 0 : lineStart(head);
    else if (key === 'End') next = (cmd || ctrl) ? n : lineEnd(head);
    else if (key === 'ArrowLeft') {
      if (!shift && s !== en && !cmd && !alt) next = s;
      else if (cmd) next = lineStart(head);
      else if (alt) next = prevWord(head);
      else next = Math.max(0, head - 1);
    } else if (key === 'ArrowRight') {
      if (!shift && s !== en && !cmd && !alt) next = en;
      else if (cmd) next = lineEnd(head);
      else if (alt) next = nextWord(head);
      else next = Math.min(n, head + 1);
    } else if (key === 'ArrowUp') {
      if (cmd || t.tagName === 'INPUT') next = 0;
      else {
        const ls = lineStart(head);
        const col = head - ls;
        if (ls === 0) next = 0;
        else { const pls = lineStart(ls - 1); next = Math.min(ls - 1, pls + col); }
      }
    } else if (key === 'ArrowDown') {
      if (cmd || t.tagName === 'INPUT') next = n;
      else {
        const ls = lineStart(head);
        const le = lineEnd(head);
        const col = head - ls;
        if (le >= n) next = n;
        else { const nls = le + 1; const nle = lineEnd(nls); next = Math.min(nle, nls + col); }
      }
    }
    try {
      if (shift) {
        if (next < anchor) t.setSelectionRange(next, anchor, 'backward');
        else t.setSelectionRange(anchor, next, 'forward');
      } else {
        t.setSelectionRange(next, next);
      }
    } catch {}
  };
  let lastCopied = '';
  const parseMods = (rawName, rawMods) => {
    const tok = (s) => {
      const l = String(s || '').trim().toLowerCase();
      if (l === 'shift') return 1;
      if (l === 'ctrl' || l === 'control') return 2;
      if (l === 'alt' || l === 'opt' || l === 'option') return 4;
      if (l === 'cmd' || l === 'command' || l === 'meta' || l === 'super') return 8;
      return 0;
    };
    let m = typeof rawMods === 'number' ? rawMods : 0;
    if (Array.isArray(rawMods)) { for (const x of rawMods) m |= tok(x); }
    else if (typeof rawMods === 'string') { for (const x of rawMods.split('+')) m |= tok(x); }
    let nm = String(rawName || 'Enter');
    if (nm.includes('+') && nm.length > 1) {
      const ps = nm.split('+');
      let pm = 0, ok = ps.length >= 2 && ps[ps.length - 1].length > 0;
      for (let i = 0; i < ps.length - 1; i++) { const b = tok(ps[i]); if (!b) { ok = false; break; } pm |= b; }
      if (ok) { m |= pm; nm = ps[ps.length - 1]; }
    }
    return [nm, m];
  };
  const press = (rawName, rawMods, st) => {
    const [name, mods] = parseMods(rawName, rawMods);
    const k = keyInfo(name);
    const t = activeCtx ? activeCtx.el : (doc.activeElement || doc.body);
    const init = Object.assign({ key: k.key, code: k.code, keyCode: k.keyCode, which: k.keyCode }, { shiftKey: !!(mods & 1), ctrlKey: !!(mods & 2), altKey: !!(mods & 4), metaKey: !!(mods & 8) });
    const go = fire(t, 'keydown', init, KeyboardEvent);
    const low = k.key.toLowerCase();
    const accel = ((mods & 8) || (mods & 2)) && !(mods & 4);
    const isPaste = low === 'v' && accel;
    const isSelectAll = low === 'a' && accel && !(mods & 1);
    const isCopy = low === 'c' && accel && !(mods & 1);
    const isCut = low === 'x' && accel && !(mods & 1);
    const isUndo = low === 'z' && accel && !(mods & 1);
    const isRedo = (low === 'z' && accel && !!(mods & 1)) || (low === 'y' && !!(mods & 2) && !(mods & 13));
    const isBold = low === 'b' && accel && !(mods & 1);
    const isItalic = low === 'i' && accel && !(mods & 1);
    const isUnderline = low === 'u' && accel && !(mods & 1);
    if (go && isPaste) {
      doPaste(t, st && st.clipboard, st && st.clipboard_html, !!(mods & 1));
    } else if (go && isCopy) {
      lastCopied = doCopyOrCut(t, false);
    } else if (go && isCut) {
      lastCopied = doCopyOrCut(t, true);
    } else if (go && isUndo) {
      if (typeof doc.execCommand === 'function') doc.execCommand('undo');
    } else if (go && isRedo) {
      if (typeof doc.execCommand === 'function') doc.execCommand('redo');
    } else if (go && isBold && t && t.isContentEditable) {
      if (typeof doc.execCommand === 'function') doc.execCommand('bold');
    } else if (go && isItalic && t && t.isContentEditable) {
      if (typeof doc.execCommand === 'function') doc.execCommand('italic');
    } else if (go && isUnderline && t && t.isContentEditable) {
      if (typeof doc.execCommand === 'function') doc.execCommand('underline');
    } else if (go && isSelectAll) {
      if (t.select) t.select();
      else if (t.isContentEditable && typeof doc.execCommand === 'function') doc.execCommand('selectAll');
    } else if (go && k.key.length === 1 && !(mods & 14)) {
      fire(t, 'keypress', init, KeyboardEvent);
      insert(t, k.key);
    }
    if (go && k.key === 'Enter') {
      fire(t, 'keypress', init, KeyboardEvent);
      if (t.tagName === 'TEXTAREA' || t.isContentEditable) insert(t, '\n');
      else if (t.form) { t.form.requestSubmit ? t.form.requestSubmit() : t.form.submit(); }
      else if (t.tagName === 'A' || t.tagName === 'BUTTON') t.click();
    }
    if (go && k.key === 'Backspace' && (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA')) {
      const s = t.selectionStart ?? t.value.length, en = t.selectionEnd ?? t.value.length;
      if (s !== en) { setValue(t, t.value.slice(0, s) + t.value.slice(en)); try { t.setSelectionRange(s, s); } catch {} }
      else if (s > 0) { setValue(t, t.value.slice(0, s - 1) + t.value.slice(s)); try { t.setSelectionRange(s - 1, s - 1); } catch {} }
      fire(t, 'input', { inputType: 'deleteContentBackward' }, InputEvent);
    } else if (go && k.key === 'Backspace' && t.isContentEditable) {
      if (typeof doc.execCommand === 'function') doc.execCommand('delete');
    }
    if (go && k.key === 'Delete' && (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA')) {
      const s = t.selectionStart ?? t.value.length, en = t.selectionEnd ?? t.value.length;
      if (s !== en) { setValue(t, t.value.slice(0, s) + t.value.slice(en)); try { t.setSelectionRange(s, s); } catch {} }
      else if (s < t.value.length) { setValue(t, t.value.slice(0, s) + t.value.slice(s + 1)); try { t.setSelectionRange(s, s); } catch {} }
      fire(t, 'input', { inputType: 'deleteContentForward' }, InputEvent);
    } else if (go && k.key === 'Delete' && t.isContentEditable) {
      if (typeof doc.execCommand === 'function') doc.execCommand('forwardDelete');
    }
    if (go && (k.key === 'ArrowLeft' || k.key === 'ArrowRight' || k.key === 'ArrowUp' || k.key === 'ArrowDown' || k.key === 'Home' || k.key === 'End')) {
      if (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA') {
        moveInputCaret(t, k.key, mods);
      } else if (t.isContentEditable) {
        const s = win.getSelection && win.getSelection();
        if (s && typeof s.modify === 'function') {
          const alter = (mods & 1) ? 'extend' : 'move';
          const isBack = k.key === 'ArrowLeft' || k.key === 'ArrowUp' || k.key === 'Home';
          const dir = isBack ? 'backward' : 'forward';
          let gran = 'character';
          if (k.key === 'Home' || k.key === 'End') gran = ((mods & 8) || (mods & 2)) ? 'documentboundary' : 'lineboundary';
          else if (k.key === 'ArrowUp' || k.key === 'ArrowDown') gran = (mods & 8) ? 'documentboundary' : 'line';
          else if (mods & 8) gran = 'lineboundary';
          else if (mods & 4) gran = 'word';
          try { s.modify(alter, dir, gran); } catch {}
        }
      }
    }
    if (go && k.key === 'Tab') {
      const f = [...doc.querySelectorAll('a[href],button,input,select,textarea,[tabindex]:not([tabindex="-1"])')].filter((x) => !x.disabled && x.getClientRects().length);
      const i = f.indexOf(t);
      const nx = f[(i + ((mods & 1) ? -1 : 1) + f.length) % f.length];
      if (nx) nx.focus();
    }
    fire(t, 'keyup', init, KeyboardEvent);
  };
  const findScrollable = (startEl, dx, dy) => {
    const canScroll = (el) => {
      if (!el || el === doc.body || el === doc.documentElement) return false;
      const cs = win.getComputedStyle ? win.getComputedStyle(el) : null;
      if (!cs) return false;
      const oy = cs.overflowY, ox = cs.overflowX;
      const vert = dy !== 0 && (oy === 'auto' || oy === 'scroll' || oy === 'overlay') && el.scrollHeight > el.clientHeight + 2;
      const horiz = dx !== 0 && (ox === 'auto' || ox === 'scroll' || ox === 'overlay') && el.scrollWidth > el.clientWidth + 2;
      return vert || horiz;
    };
    if (startEl) {
      let cur = startEl;
      for (let g = 0; g < 32 && cur; g++) {
        if (canScroll(cur)) return cur;
        cur = cur.parentElement || (cur.getRootNode && cur.getRootNode().host) || null;
      }
      return startEl;
    }
    const se = doc.scrollingElement || doc.documentElement;
    if (se) {
      const canWinY = dy !== 0 && se.scrollHeight > se.clientHeight + 2 && ((dy > 0 && se.scrollTop + se.clientHeight < se.scrollHeight - 1) || (dy < 0 && se.scrollTop > 1));
      const canWinX = dx !== 0 && se.scrollWidth > se.clientWidth + 2;
      if (canWinY || canWinX) return win;
    }
    // Modern SPAs (Gmail, Slack, Notion, modals) lock window overflow and scroll an inner container.
    let best = null, bestScore = 0;
    const scanScroll = (root, inDialog) => {
      const list = root && root.querySelectorAll ? root.querySelectorAll('*') : [];
      for (const el of list) {
        if (el.id === '__diri_cursor') continue;
        if (canScroll(el)) {
          const r = el.getBoundingClientRect ? el.getBoundingClientRect() : { width: 0, height: 0 };
          const area = r.width * r.height;
          if (area > 4000) {
            const score = area * (inDialog ? 10 : 1);
            if (score > bestScore) { bestScore = score; best = el; }
          }
        }
        if (el.shadowRoot) scanScroll(el.shadowRoot, inDialog);
      }
    };
    const dlg = doc.querySelector('[role="dialog"],dialog[open],[aria-modal="true"]');
    if (dlg) scanScroll(dlg, true);
    if (!best) scanScroll(doc.body || doc.documentElement, false);
    return best || win;
  };
  // Watches what the click on `t` does to the page. clickEffect reads the answer:
  //   changed   something a person could see, or the browser took over (a link, a form)
  //   pressed   only the look of the button itself changed, as on any press
  //   none      nothing
  // Anything it cannot place counts as changed, because "none" may lead to a second click.
  const watchClick = (t) => {
    const ctl = (t.tagName === 'LABEL' && t.control) || TG.box(t) || t;
    const look = (e) => e.closest('a,button,label,summary,[role=button],[role=link],[role=tab],[role=menuitem],[role=option],[role=checkbox],[role=radio],[role=switch]') || e;
    const button = look(t);
    const was = document.activeElement;
    // Not the page's doing: Diri's cursor, and other extensions' frames (pageLiftFrames).
    const own = (n) => n.nodeType === 1 && (n.id === '__diri_cursor' || n.id === '__diri_som' || (n.tagName === 'IFRAME' && /^[a-z-]+-extension:\/\//.test(n.src)));
    const docs = [];
    const collect = (root) => {
      docs.push(root);
      for (const el of root.querySelectorAll('*')) {
        if (el.id === '__diri_cursor') continue;
        let sh = el.shadowRoot;
        try { sh = chrome.dom.openOrClosedShadowRoot(el) || sh; } catch {}
        if (sh) collect(sh);
        if (el.tagName === 'IFRAME') { try { if (el.contentDocument) collect(el.contentDocument); } catch {} }
      }
    };
    collect(document);
    const fields = () => {
      const out = [];
      for (const d of docs) for (const f of d.querySelectorAll('input,textarea,select,details,dialog')) out.push(f, f.type === 'password' ? f.value.length : f.value, !!f.checked, !!f.open, f.selectedIndex);
      return out;
    };
    const scrolls = () => {
      const out = [scrollX, scrollY];
      for (let p = t; p; p = p.parentElement || (p.getRootNode().host || null)) out.push(p.scrollLeft, p.scrollTop);
      return out;
    };
    const same = (a, b) => a.length === b.length && a.every((v, i) => v === b[i]);
    const before = new Map(), looks = new Map(); // element -> attribute -> first value
    const moved = (map) => [...map].some(([el, m]) => Object.keys(m).some((k) => el.getAttribute(k) !== m[k]));
    let changed = false, pressing = true;
    let f0 = fields(), s0 = scrolls(), href = location.href, event = null;
    const read = (records) => {
      for (const r of records) {
        if (own(r.target)) continue;
        if (r.type === 'attributes') {
          if (r.attributeName.startsWith('data-diri')) continue;
          const onButton = button.contains(r.target) || r.target.contains(button) || r.target === was;
          const map = pressing && onButton && /^(class|style|data-.*)$/.test(r.attributeName) ? looks : before;
          if (!map.has(r.target)) map.set(r.target, {});
          const m = map.get(r.target);
          if (!(r.attributeName in m)) m[r.attributeName] = r.oldValue;
        } else if (r.type === 'childList') {
          if (![...r.addedNodes, ...r.removedNodes].every(own)) changed = true;
        } else changed = true;
      }
    };
    const mo = new MutationObserver(read);
    for (const d of docs) mo.observe(d, { subtree: true, childList: true, characterData: true, attributes: true, attributeOldValue: true });
    const SEEN = ['input', 'change', 'submit', 'invalid', 'toggle', 'beforetoggle', 'play', 'pause', 'copy', 'cut', 'fullscreenchange', 'pagehide', 'beforeunload', 'scroll'];
    const onSeen = (e) => {
      if (e.type !== 'scroll' || (e.target.nodeType === 1 && !e.target.contains(t))) changed = true;
    };
    const onClick = (e) => { read(mo.takeRecords()); pressing = false; event = e; };
    for (const n of SEEN) addEventListener(n, onSeen, true);
    addEventListener('click', onClick, true);
    const answer = () => {
      read(mo.takeRecords());
      if (moved(before) || location.href !== href || !t.isConnected || !same(f0, fields()) || !same(s0, scrolls())) changed = true;
      // pageStep focuses the target itself; only a move past that, or a field taking the caret, counts.
      const at = document.activeElement;
      if (at !== was && at !== document.body && !(button.contains(at) || at.contains(button))) changed = true;
      if (at !== was && at && at.matches('input:not([type=checkbox]):not([type=radio]):not([type=button]):not([type=submit]),textarea,select,iframe,[contenteditable]')) changed = true;
      const link = event && !event.defaultPrevented && event.composedPath().find((n) => n.tagName === 'A' && n.href);
      if (link && !/^javascript:/i.test(link.getAttribute('href')) && link.getAttribute('href') !== '#' && link.href.split('#')[0] !== location.href.split('#')[0]) changed = true;
      return changed ? 'changed' : (moved(looks) ? 'pressed' : 'none');
    };
    if (window.__diriProbe) window.__diriProbe.stop();
    const probe = (window.__diriProbe = {
      read: answer,
      // From here only what the second, real click does counts.
      again() { answer(); before.clear(); looks.clear(); changed = false; pressing = true; f0 = fields(); s0 = scrolls(); href = location.href; event = null; },
      stop() {
        mo.disconnect();
        for (const n of SEEN) removeEventListener(n, onSeen, true);
        removeEventListener('click', onClick, true);
        delete window.__diriProbe;
      },
      // Where a real click lands on the target now, or null when something else is there.
      aim(x, y) {
        const deep = (px, py) => {
          let d = document, ox = 0, oy = 0, hit = null;
          for (let i = 0; i < 12; i++) {
            const h = d.elementFromPoint(px - ox, py - oy);
            if (!h || h === hit) break;
            hit = h;
            if (h.shadowRoot) { d = h.shadowRoot; continue; }
            let inner = null;
            try { inner = h.tagName === 'IFRAME' && h.contentDocument; } catch {}
            if (!inner) break;
            const r = h.getBoundingClientRect();
            ox += r.left + h.clientLeft; oy += r.top + h.clientTop; d = inner;
          }
          return hit;
        };
        const up = (n) => n.parentElement || (n.getRootNode().host || null) || null;
        const inside = (n) => { for (let p = n; p; p = up(p)) if (p === t) return true; return false; };
        const on = (px, py) => {
          const hit = deep(px, py);
          if (!hit || !(inside(hit) || look(hit) === button)) return false;
          const nested = hit.closest('a[href],button,input,select,textarea');
          return !nested || nested === ctl || nested.contains(t) || !inside(nested);
        };
        if (typeof x === 'number') return on(x, y) ? { x, y } : null;
        const r = t.getBoundingClientRect();
        let ox = 0, oy = 0;
        for (let w = t.ownerDocument.defaultView; w && w !== window && w.frameElement; w = w.parent) {
          const fr = w.frameElement.getBoundingClientRect();
          ox += fr.left + w.frameElement.clientLeft; oy += fr.top + w.frameElement.clientTop;
        }
        const dx = Math.min(10, r.width / 4);
        for (const [a, b] of [[r.width / 2, r.height / 2], [dx, r.height / 2], [r.width - dx, r.height / 2]]) {
          const p = { x: ox + r.left + a, y: oy + r.top + b };
          if (on(p.x, p.y)) return p;
        }
        return null;
      },
    });
    const label = elLabel(ctl);
    probe.about = {
      name: label ? JSON.stringify(label.length > 40 ? label.slice(0, 39) + '…' : label) : 'that ' + (kind(ctl) === 'el' ? 'spot' : kind(ctl)),
      disabled: !!ctl.disabled || !!t.closest('[aria-disabled=true],fieldset:disabled'),
      // Drawn or foreign content changes without the page knowing; a chosen radio has nothing to do.
      blind: /^(CANVAS|VIDEO|AUDIO|IFRAME|EMBED|OBJECT|HTML|BODY)$/.test(t.tagName) || (ctl.type === 'radio' && ctl.checked),
    };
    return probe;
  };
  const op = String(step.op || step.action || "").toLowerCase();
  switch (op) {
    case 'click': {
      const t = e || doc.elementFromPoint(step.x, step.y) || doc.body;
      const r = t.getBoundingClientRect();
      // Preserve exact viewport (step.x, step.y) for coordinate clicks on <canvas> / grids!
      const cx = (!e && typeof step.x === 'number') ? step.x : (r.left + r.width / 2);
      const cy = (!e && typeof step.y === 'number') ? step.y : (r.top + r.height / 2);
      const pt = { clientX: cx, clientY: cy, button: step.right ? 2 : 0, view: win };
      const probe = step.probe ? watchClick(t) : null;
      fire(t, 'pointerover', pt, PointerEvent); fire(t, 'mouseover', pt, MouseEvent);
      fire(t, 'pointerdown', pt, PointerEvent); fire(t, 'mousedown', pt, MouseEvent);
      if (t.focus) t.focus({ preventScroll: true });
      fire(t, 'pointerup', pt, PointerEvent); fire(t, 'mouseup', pt, MouseEvent);
      if (step.right) { fire(t, 'contextmenu', pt, MouseEvent); return {}; }
      if (!e && t.tagName === 'CANVAS') {
        fire(t, 'click', Object.assign({ detail: 1 }, pt), MouseEvent);
        if (step.double) {
          fire(t, 'pointerdown', Object.assign({ detail: 2 }, pt), PointerEvent);
          fire(t, 'mousedown', Object.assign({ detail: 2 }, pt), MouseEvent);
          fire(t, 'pointerup', Object.assign({ detail: 2 }, pt), PointerEvent);
          fire(t, 'mouseup', Object.assign({ detail: 2 }, pt), MouseEvent);
          fire(t, 'click', Object.assign({ detail: 2 }, pt), MouseEvent);
          fire(t, 'dblclick', Object.assign({ detail: 2 }, pt), MouseEvent);
        }
      } else {
        t.click();
        if (step.double) { t.click(); fire(t, 'dblclick', Object.assign({ detail: 2 }, pt), MouseEvent); }
      }
      return probe ? { probe: probe.about } : {};
    }
    case 'fill':
    case 'type': {
      let t = e || (activeCtx ? activeCtx.el : doc.activeElement);
      if (!e && (!t || (t.tagName !== 'INPUT' && t.tagName !== 'TEXTAREA' && t.tagName !== 'SELECT' && !t.isContentEditable))) {
        const wysiwyg = doc.querySelector('textarea.excalidraw-wysiwyg, .excalidraw-textEditorContainer textarea, textarea:not([hidden]):not([aria-hidden="true"])');
        if (wysiwyg) t = wysiwyg;
      }
      if (!t) return { err: 'nothing is focused' };
      const mode = fillMode(step);
      const selectText = (el, needle, wantNth) => {
        if (!el || !needle) return false;
        el.focus({ preventScroll: true });
        if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') {
          const v = String(el.value || '');
          let pos = -1, from = 0;
          for (let k = 0; k <= (wantNth || 0); k++) {
            pos = v.indexOf(needle, from);
            if (pos < 0) return false;
            from = pos + needle.length;
          }
          try { el.setSelectionRange(pos, pos + needle.length); return true; } catch { return false; }
        }
        if (el.isContentEditable) {
          const tw = doc.createTreeWalker(el, NodeFilter.SHOW_TEXT);
          const segs = [];
          let full = '', nd;
          while ((nd = tw.nextNode())) {
            const s = nd.data || '';
            if (!s.length) continue;
            segs.push({ node: nd, start: full.length, end: full.length + s.length });
            full += s;
          }
          let pos = -1, from = 0;
          for (let k = 0; k <= (wantNth || 0); k++) {
            pos = full.indexOf(needle, from);
            if (pos < 0) return false;
            from = pos + needle.length;
          }
          const endPos = pos + needle.length;
          let sn = null, so = 0, en = null, eo = 0;
          for (const sg of segs) {
            if (!sn && pos >= sg.start && pos < sg.end) { sn = sg.node; so = pos - sg.start; }
            if (endPos > sg.start && endPos <= sg.end) { en = sg.node; eo = endPos - sg.start; break; }
          }
          if (!sn || !en) return false;
          const sl = win.getSelection();
          if (!sl) return false;
          const r = doc.createRange();
          r.setStart(sn, so);
          r.setEnd(en, eo);
          sl.removeAllRanges();
          sl.addRange(r);
          return true;
        }
        return false;
      };
      if (step.select_text) {
        if (!selectText(t, String(step.select_text), step.nth || 0)) {
          return { err: `select_text ${JSON.stringify(step.select_text)} not found` };
        }
        if (step.text) {
          insert(t, step.text);
          if (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA') fire(t, 'change', {}, Event);
        }
        if (step.submit) press('Enter', 0);
        return {};
      }
      if (t.tagName === 'SELECT') {
        t.focus({ preventScroll: true });
        const o = [...t.options].find((o) => o.value === step.text || o.text.trim() === step.text);
        if (!o) return { err: 'no-option' };
        t.value = o.value;
        fire(t, 'input', {}, Event); fire(t, 'change', {}, Event);
      } else if (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA') {
        const ty = (t.type || 'text').toLowerCase();
        if (ty === 'file') return { err: 'use op:"upload" with paths:[...] for file inputs' };
        if (ty === 'checkbox' || ty === 'radio') { t.focus({ preventScroll: true }); t.click(); }
        else if (t.tagName === 'INPUT' && /^(date|time|datetime-local|month|week|range|color)$/.test(ty)) {
          t.focus({ preventScroll: true });
          setValue(t, step.text || '');
          fire(t, 'input', { inputType: 'insertText', data: step.text || '' }, InputEvent);
          fire(t, 'change', {}, Event);
        } else if (mode === 'replace') {
          t.focus({ preventScroll: true });
          setValue(t, '');
          if (step.text) insert(t, step.text);
          else fire(t, 'input', { inputType: 'deleteContentBackward' }, InputEvent);
          fire(t, 'change', {}, Event);
        } else {
          placeCaret(t, mode);
          if (step.text) {
            insert(t, step.text);
            fire(t, 'change', {}, Event);
          }
        }
      } else if (t.isContentEditable) {
        const prep = prepareContentEditable(t, doc, win, mode, false);
        if (step.text) {
          insert(t, step.text);
        } else if (mode === 'replace' && !prep.preserved) {
          doc.execCommand('delete');
        }
      } else return { err: 'not a text field' };
      if (step.submit) press('Enter', 0);
      return {};
    }
    case 'key':
    case 'press':
      press(step.key || 'Enter', step.mods || 0, step);
      return lastCopied ? { copied: lastCopied } : {};
    case 'hover': {
      const t = e || doc.elementFromPoint(step.x, step.y) || doc.body;
      const r = t.getBoundingClientRect();
      const pt = { clientX: r.left + r.width / 2, clientY: r.top + r.height / 2, view: win };
      fire(t, 'pointerover', pt, PointerEvent); fire(t, 'mouseover', pt, MouseEvent);
      fire(t, 'pointerenter', pt, PointerEvent); fire(t, 'mouseenter', pt, MouseEvent);
      fire(t, 'pointermove', pt, PointerEvent); fire(t, 'mousemove', pt, MouseEvent);
      return {};
    }
    case 'drag': {
      const vw = win.innerWidth || 1280, vh = win.innerHeight || 800;
      const fHit = step.from_ref ? findDeep(document, `[data-diri-ref="${String(step.from_ref).replace(/^@/, '')}"]`, document, window)
        : ((step.from_role || step.from_name) ? findSemantic(step.from_role, step.from_name, 0, true) : null);
      const tHit = step.to_ref ? findDeep(document, `[data-diri-ref="${String(step.to_ref).replace(/^@/, '')}"]`, document, window)
        : ((step.to_role || step.to_name) ? findSemantic(step.to_role, step.to_name, 0, true) : null);
      const sr = (fHit && fHit.el) ? fHit.el.getBoundingClientRect() : (e ? e.getBoundingClientRect() : null);
      const dr = (tHit && tHit.el) ? tHit.el.getBoundingClientRect() : null;
      const edge = String(step.from_edge || step.edge || 'center').trim().toLowerCase();
      let x0 = (step.x0 ?? 0.3) * vw, y0 = (step.y0 ?? 0.5) * vh;
      if (sr) {
        const ix = Math.min(4, sr.width * 0.25), iy = Math.min(4, sr.height * 0.25);
        x0 = sr.left + sr.width / 2; y0 = sr.top + sr.height / 2;
        if (edge === 'top') y0 = sr.top + iy;
        else if (edge === 'bottom') y0 = sr.bottom - iy;
        else if (edge === 'left') x0 = sr.left + ix;
        else if (edge === 'right') x0 = sr.right - ix;
      }
      const hasDelta = (typeof step.dx === 'number' || typeof step.dy === 'number');
      let x1 = dr ? dr.left + dr.width / 2 : (hasDelta ? x0 + (step.dx || 0) : (step.x1 ?? 0.7) * vw);
      let y1 = dr ? dr.top + dr.height / 2 : (hasDelta ? y0 + (step.dy || 0) : (step.y1 ?? 0.5) * vh);
      const src = (fHit && fHit.el) || e || doc.elementFromPoint(x0, y0) || doc.body;
      const dst = (tHit && tHit.el) || doc.elementFromPoint(x1, y1) || doc.body;
      const [, dmods] = parseMods('Enter', step.mods || 0);
      const mf = { shiftKey: !!(dmods & 1), ctrlKey: !!(dmods & 2), altKey: !!(dmods & 4), metaKey: !!(dmods & 8) };
      const dt = typeof DataTransfer === 'function' ? new DataTransfer() : undefined;
      const p0 = Object.assign({ clientX: x0, clientY: y0, button: 0, buttons: 1, view: win }, mf);
      const p1 = Object.assign({ clientX: x1, clientY: y1, button: 0, buttons: 0, view: win }, mf);
      fire(src, 'pointerdown', p0, PointerEvent); fire(src, 'mousedown', p0, MouseEvent);
      if (typeof DragEvent === 'function') fire(src, 'dragstart', Object.assign({ dataTransfer: dt }, p0), DragEvent);
      for (let i = 1; i <= 5; i++) {
        const f = i / 5;
        const pm = Object.assign({ clientX: x0 + (x1 - x0) * f, clientY: y0 + (y1 - y0) * f, buttons: 1, view: win }, mf);
        const over = doc.elementFromPoint(pm.clientX, pm.clientY) || dst;
        fire(over, 'pointermove', pm, PointerEvent); fire(over, 'mousemove', pm, MouseEvent);
        if (typeof DragEvent === 'function') fire(over, 'dragover', Object.assign({ dataTransfer: dt }, pm), DragEvent);
      }
      if (typeof DragEvent === 'function') {
        fire(dst, 'dragenter', Object.assign({ dataTransfer: dt }, p1), DragEvent);
        fire(dst, 'dragover', Object.assign({ dataTransfer: dt }, p1), DragEvent);
        fire(dst, 'drop', Object.assign({ dataTransfer: dt }, p1), DragEvent);
        fire(src, 'dragend', Object.assign({ dataTransfer: dt }, p1), DragEvent);
      }
      fire(dst, 'pointerup', p1, PointerEvent); fire(dst, 'mouseup', p1, MouseEvent);
      return {};
    }
    case 'clear': {
      const t = e || (activeCtx ? activeCtx.el : doc.activeElement);
      if (!t) return { err: 'nothing is focused' };
      t.focus({ preventScroll: true });
      if (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA') {
        setValue(t, '');
        fire(t, 'input', { inputType: 'deleteContentBackward' }, InputEvent);
        fire(t, 'change', {}, Event);
      } else if (t.isContentEditable) {
        const prep = prepareContentEditable(t, doc, win, 'replace', true);
        if (!prep.preserved) doc.execCommand('delete');
      }
      return {};
    }
    case 'scroll_to': {
      if (e) e.scrollIntoView({ block: 'center', inline: 'center' });
      return {};
    }
    case 'select': {
      const t = e || (activeCtx ? activeCtx.el : doc.activeElement);
      if (!t) return { err: 'missing' };
      const want = String(step.text || '').trim().toLowerCase();
      if (t.tagName === 'SELECT') {
        const o = [...t.options].find((o) => o.value.toLowerCase() === want || o.text.trim().toLowerCase() === want)
          || [...t.options].find((o) => o.text.trim().toLowerCase().includes(want));
        if (!o) return { err: 'no-option' };
        t.value = o.value;
        fire(t, 'input', {}, Event); fire(t, 'change', {}, Event);
        return {};
      }
      // Custom ARIA combobox / listbox dropdown: click trigger, pick visible option (even if portaled to body).
      t.focus({ preventScroll: true });
      t.click();
      const opts = [...doc.querySelectorAll('[role=option],[role=menuitem],[role=menuitemradio],[role=listbox] li,[role=menu] button')].filter(isShown);
      const hit = opts.find((o) => clean(o.innerText || o.getAttribute('aria-label')).toLowerCase() === want)
        || opts.find((o) => clean(o.innerText || o.getAttribute('aria-label')).toLowerCase().includes(want));
      if (hit) {
        hit.scrollIntoView({ block: 'nearest' });
        hit.click();
        return {};
      }
      return { customSelectPending: want };
    }
    case 'scroll': {
      const dx = step.dx || 0, dy = step.dy !== undefined ? step.dy : (dx === 0 ? 600 : 0);
      const target = findScrollable(e, dx, dy);
      if (target && typeof target.scrollBy === 'function') target.scrollBy(dx, dy);
      else win.scrollBy(dx, dy);
      return {};
    }
    case 'text': {
      const want = String(step.text || '').toLowerCase();
      const hasIn = (root) => {
        if (!root) return false;
        const txt = (root.body ? root.body.innerText : root.textContent) || '';
        if (txt.toLowerCase().includes(want)) return true;
        // Also match visible enabled accessible names (aria-label / title / placeholder / alt)
        // so icon-only toolbars (tldraw "Rectangle — R", Figma "Shapes") never burn 6s timeouts!
        if (root.querySelectorAll) {
          const labeled = root.querySelectorAll('[aria-label],[title],[placeholder],[alt]');
          for (const el of labeled) {
            if (el.disabled || el.getAttribute('aria-disabled') === 'true') continue;
            const a = ((el.getAttribute('aria-label') || '') + ' ' + (el.getAttribute('title') || '') + ' ' + (el.getAttribute('placeholder') || '') + ' ' + (el.getAttribute('alt') || '')).toLowerCase();
            if (a.includes(want)) {
              const r = el.getBoundingClientRect ? el.getBoundingClientRect() : null;
              if (!r || (r.width > 0 && r.height > 0)) return true;
            }
          }
          const all = root.querySelectorAll('*');
          for (const el of all) {
            if (el.shadowRoot && hasIn(el.shadowRoot)) return true;
            if (el.tagName === 'IFRAME') { try { if (el.contentDocument && hasIn(el.contentDocument)) return true; } catch {} }
          }
        }
        return false;
      };
      return { has: hasIn(document) };
    }
  }
  return { err: 'unsupported step' };
}

// ── Timing (Diri's local trace: where a command spent its time; no page content) ──

//   load    waiting for a load, for the page to go quiet, or for an element to appear
//   script  page scripts
//   shot    a screenshot, with the debugger work around it
//   wait    pauses the agent asked for (op:"wait")
//   input   the debugger: attaching, real mouse and keys, and the pauses that belong to them
//   click   looking for what a click did (followClick)
// The rest of a command's time is Chrome's tab calls and the worker itself.
const TIMED = ["load", "script", "shot", "wait", "input", "click"];
const timing = new Map(); // tabId -> { one number per name above, busy }

function tm(tabId) {
  let x = timing.get(tabId);
  if (!x) {
    x = { busy: 0 };
    for (const k of TIMED) x[k] = 0;
    timing.set(tabId, x);
  }
  return x;
}

// Time inside a load wait is load, even when the wait runs page scripts: the outermost name counts.
async function timed(tabId, kind, fn) {
  const x = tm(tabId);
  const outer = x.busy === 0;
  x.busy++;
  const t0 = performance.now();
  try {
    return await fn();
  } finally {
    x.busy--;
    if (outer) x[kind] += performance.now() - t0;
  }
}

// A pause that belongs to `kind`.
function pause(tabId, kind, ms) {
  return timed(tabId, kind, () => sleep(ms));
}

// ── Running page scripts ──

const RUN_TIMEOUT = Symbol("run_timeout");
// What a page script returns in a document that does not have controls.js yet.
const NO_CONTROLS = "no-controls";

async function run(tabId, func, args = [], world = "ISOLATED", timeoutMs = 6000, frameId = 0) {
  return await timed(tabId, "script", async () => {
    const target = frameId > 0 ? { tabId, frameIds: [frameId] } : { tabId };
    const once = () => chrome.scripting.executeScript({ target, func, args, world }).then(([r]) => (r ? r.result : undefined));
    const p = once().then(async (res) => {
      if (res !== NO_CONTROLS) return res;
      await chrome.scripting.executeScript({ target, files: ["controls.js"] });
      return await once();
    });
    if (timeoutMs > 0) {
      const res = await withTimeout(p, timeoutMs, RUN_TIMEOUT);
      if (res === RUN_TIMEOUT) throw fail("script_timeout", "page script timed out (a browser alert/confirm/prompt dialog may be open — handle with op:\"dialog\")");
      return res;
    }
    return await p;
  });
}

// The tab may be between documents; one retry after it loads.
async function runSafe(tabId, func, args = [], frameId = 0) {
  try {
    return await run(tabId, func, args, "ISOLATED", 6000, frameId);
  } catch {
    await waitLoad(tabId, 5000);
    return await run(tabId, func, args, "ISOLATED", 6000, frameId);
  }
}

async function waitLoad(tabId, cap) {
  return await timed(tabId, "load", () => waitLoadRaw(tabId, cap));
}

async function waitLoadRaw(tabId, cap) {
  let tab;
  try {
    tab = await chrome.tabs.get(tabId);
  } catch {
    return;
  }
  if (tab.status === "complete") return;
  let on;
  const done = new Promise((res) => {
    on = (id, ch) => {
      if (id === tabId && ch.status === "complete") res();
    };
    chrome.tabs.onUpdated.addListener(on);
  });
  // Chrome wakes a hidden page's timers once a second, so a page that loads its parts from timers
  // would take seconds longer here than in front of a person: run them when they are due.
  let over = false;
  const left = withTimeout(done, cap).finally(() => { over = true; });
  while (!over) {
    const pump = chrome.scripting.executeScript({ target: { tabId }, func: pagePump, world: "MAIN", injectImmediately: true }).catch(() => {});
    await Promise.race([left, Promise.all([pump, sleep(25)])]);
  }
  chrome.tabs.onUpdated.removeListener(on);
}

// Loaded, and no DOM change for `quietMs`. A navigation in flight shows as a failed probe
// (the old document is gone) or a status of "loading".
async function settle(tabId, capMs, quietMs) {
  return await timed(tabId, "load", () => settleRaw(tabId, capMs, quietMs));
}

async function settleRaw(tabId, capMs, quietMs) {
  const t0 = performance.now();
  while (performance.now() - t0 < capMs) {
    let tab, st;
    try {
      [tab, st] = await Promise.all([
        chrome.tabs.get(tabId),
        run(tabId, pagePumpQuiet, [], "MAIN").catch(() => null),
      ]);
      if (tab.status !== "complete") {
        await waitLoad(tabId, Math.max(50, capMs - (performance.now() - t0)));
        continue;
      }
      if (!st) {
        await sleep(12);
        continue;
      }
    } catch {
      await sleep(12);
      continue;
    }
    let need = quietMs;
    let busy = st.ready !== "complete";
    if (st.tracked && st.sinceLoad < 1e9) {
      // The page's own timers and short fetches tell "still building" from "done"; once idle,
      // 15ms quiet is plenty without waiting out the full fallback threshold.
      busy = busy || st.fetches > 0 || st.answering || (st.timers > 0 && st.sinceLoad < 1500);
      need = Math.min(quietMs, 15);
    }
    if (!busy && st.quiet >= need) return;
    // Escape hatch for live SPAs (Gmail, Slack, Linear) whose background syncs never stop:
    // if document is complete and DOM has been quiet for >=300ms after >=350ms elapsed, settle now.
    if (st.ready === "complete" && st.quiet >= 300 && (performance.now() - t0) >= 350) return;
    await sleep(busy ? 10 : Math.max(8, Math.min(12, need - st.quiet)));
  }
}

// Per-tab timer injection for documents markAgentTabs does not reach (no mark, or an approved
// tab of the person's). Only this tab; timers.js does nothing where it already ran.
async function watchTab(tabId) {
  const inject = () => {
    chrome.scripting.executeScript({ target: { tabId }, files: ["timers.js"], world: "MAIN" }).catch(() => {});
  };
  const onUpd = (id, ch) => {
    if (id === tabId && ch.status === "loading") inject();
  };
  chrome.tabs.onUpdated.addListener(onUpd);
  inject();
  return () => {
    chrome.tabs.onUpdated.removeListener(onUpd);
  };
}

// ── Debugger (trusted input, screenshots): sticky across bursts, idle-detached cleanly ──

function cancelScheduledDetach(tabId) {
  const tid = detachTimers.get(tabId);
  if (tid !== undefined) {
    clearTimeout(tid);
    detachTimers.delete(tabId);
  }
}

// The browser refuses the debugger on a page that holds a frame of another extension, and drops
// it when one appears. Password managers put such a frame next to a focused field and often
// leave it there. Where the debugger is needed, those frames leave the page until the command ends
// (putFramesBack); the page's own elements are not touched.
const OTHER_EXT = /extension:\/\/ URL of different extension/;
const lifted = new Set(); // tabs with frames out of the page

function pageLiftFrames() {
  const held = (window.__diriFrames = window.__diriFrames || []);
  const open = (el) => {
    try { return chrome.dom.openOrClosedShadowRoot(el); } catch { return el.shadowRoot; }
  };
  const scan = (root) => {
    for (const el of root.querySelectorAll("*")) {
      if (el.tagName === "IFRAME" && /^[a-z-]+-extension:\/\//.test(el.src)) {
        held.push({ el, parent: el.parentNode, next: el.nextSibling });
        el.remove();
        continue;
      }
      const sh = open(el);
      if (sh) scan(sh);
    }
  };
  scan(document);
  return held.length;
}

function pagePutFramesBack() {
  for (const { el, parent, next } of (window.__diriFrames || []).reverse()) {
    if (!el.isConnected && parent.isConnected) parent.insertBefore(el, next && next.parentNode === parent ? next : null);
  }
  window.__diriFrames = [];
}

async function putFramesBack(tabId) {
  if (!lifted.delete(tabId)) return;
  await detach(tabId); // the browser would end the session anyway
  await run(tabId, pagePutFramesBack).catch(() => {});
}

async function attach(tabId, mayLift = true) {
  cancelScheduledDetach(tabId);
  if (attached.has(tabId)) return;
  await timed(tabId, "input", () => attachRaw(tabId, mayLift));
}

async function attachRaw(tabId, mayLift) {
  for (let tries = 0; ; tries++) {
    try {
      await chrome.debugger.attach({ tabId }, "1.3");
      break;
    } catch (e) {
      const why = String(e && e.message);
      if (tries > 0 && tries < 5 && /^Another debugger/.test(why)) {
        // Our own refused session (see cdp); it can be closed now that the frame is gone.
        await chrome.debugger.detach({ tabId }).catch(() => {});
        continue;
      }
      if (!mayLift || tries >= 5 || !OTHER_EXT.test(why)) throw e;
      lifted.add(tabId);
      await run(tabId, pageLiftFrames);
      if (tries) await sleep(20 * tries); // the frame's process goes a moment after the element
    }
  }
  attached.add(tabId);
}

async function detach(tabId) {
  cancelScheduledDetach(tabId);
  screencasts.delete(tabId);
  if (!attached.has(tabId)) return;
  attached.delete(tabId);
  try {
    await chrome.debugger.detach({ tabId });
  } catch {}
}

function scheduleDetach(tabId, delayMs = DETACH_IDLE_MS) {
  if (!attached.has(tabId) || screencasts.has(tabId)) return;
  cancelScheduledDetach(tabId);
  const tid = setTimeout(() => {
    detachTimers.delete(tabId);
    if (inflight > 0 || screencasts.has(tabId)) {
      scheduleDetach(tabId, delayMs);
      return;
    }
    detach(tabId).catch(() => {});
  }, delayMs);
  detachTimers.set(tabId, tid);
}

chrome.debugger.onDetach.addListener((src) => {
  cancelScheduledDetach(src.tabId);
  screencasts.delete(src.tabId);
  attached.delete(src.tabId);
  pendingDialogs.delete(src.tabId);
});

chrome.debugger.onEvent.addListener((src, method, params) => {
  if (method === "Page.javascriptDialogOpening" && src && src.tabId !== undefined) {
    pendingDialogs.set(src.tabId, {
      type: (params && params.type) || "alert",
      message: (params && params.message) || "",
      defaultPrompt: (params && params.defaultPrompt) || "",
    });
    const armed = armedDialogs.get(src.tabId);
    if (armed) {
      armedDialogs.delete(src.tabId);
      cdpRaw(src.tabId, "Page.handleJavaScriptDialog", armed).catch(() => {});
    }
  } else if (method === "Page.javascriptDialogClosed" && src && src.tabId !== undefined) {
    pendingDialogs.delete(src.tabId);
  } else if (method === "Page.screencastFrame" && src && src.tabId !== undefined) {
    const sid = params && params.sessionId;
    if (sid !== undefined) {
      cdpRaw(src.tabId, "Page.screencastFrameAck", { sessionId: sid }).catch(() => {});
    }
    const sc = screencasts.get(src.tabId);
    if (sc && params && params.data) {
      const now = Date.now();
      if (now - sc.lastTs >= sc.minGapMs) {
        sc.lastTs = now;
        if (sc.frames.length >= sc.maxFrames) sc.frames.shift();
        sc.frames.push({ ts: now, data: params.data });
      }
    }
  }
});

async function cdp(tabId, method, params = {}, mayLift = true) {
  return await timed(tabId, "input", () => cdpRaw(tabId, method, params, mayLift));
}

async function cdpRaw(tabId, method, params = {}, mayLift = true) {
  try {
    return await chrome.debugger.sendCommand({ tabId }, method, params);
  } catch (e) {
    // Another extension's frame appeared since the last command, and this one never ran. The
    // session is gone, or still there and refusing everything; either way it starts over.
    const why = String(e && e.message);
    if (!/^Debugger is not attached/.test(why) && !OTHER_EXT.test(why)) throw e;
    await detach(tabId);
    await attach(tabId, mayLift);
    if (/^Input\./.test(method)) await chrome.debugger.sendCommand({ tabId }, "Emulation.setFocusEmulationEnabled", { enabled: true });
    return await chrome.debugger.sendCommand({ tabId }, method, params);
  }
}

// Turns on the events that tell of a dialog. The page answers this one itself, so on a page that
// is stuck (a dialog, a long script) it can take as long as the page does.
function pageEvents(tabId) {
  return withTimeout(cdp(tabId, "Page.enable").catch(() => {}), 1500);
}

const CDP_KEYS = { Enter: [13, "\r"], Tab: [9, ""], Escape: [27, ""], Backspace: [8, ""], Delete: [46, ""], ArrowDown: [40, ""], ArrowUp: [38, ""], ArrowLeft: [37, ""], ArrowRight: [39, ""], PageDown: [34, ""], PageUp: [33, ""], Home: [36, ""], End: [35, ""], " ": [32, " "] };
const KEY_ALIASES = { enter: "Enter", return: "Enter", tab: "Tab", escape: "Escape", esc: "Escape", backspace: "Backspace", delete: "Delete", space: " ", down: "ArrowDown", up: "ArrowUp", left: "ArrowLeft", right: "ArrowRight", arrowdown: "ArrowDown", arrowup: "ArrowUp", arrowleft: "ArrowLeft", arrowright: "ArrowRight", pagedown: "PageDown", pageup: "PageUp", home: "Home", end: "End" };

function normalizeKeyAndMods(rawName, rawMods) {
  const tok = (s) => {
    const l = String(s || "").trim().toLowerCase();
    if (l === "shift") return 1;
    if (l === "ctrl" || l === "control") return 2;
    if (l === "alt" || l === "opt" || l === "option") return 4;
    if (l === "cmd" || l === "command" || l === "meta" || l === "super") return 8;
    return 0;
  };
  let mods = typeof rawMods === "number" ? rawMods : 0;
  if (Array.isArray(rawMods)) { for (const x of rawMods) mods |= tok(x); }
  else if (typeof rawMods === "string") { for (const x of rawMods.split("+")) mods |= tok(x); }
  let name = String(rawName || "Enter");
  if (name.includes("+") && name.length > 1) {
    const ps = name.split("+");
    let pm = 0, ok = ps.length >= 2 && ps[ps.length - 1].length > 0;
    for (let i = 0; i < ps.length - 1; i++) { const b = tok(ps[i]); if (!b) { ok = false; break; } pm |= b; }
    if (ok) { mods |= pm; name = ps[ps.length - 1]; }
  }
  return [name, mods];
}

async function cdpKey(tabId, rawName, rawMods) {
  const [name, mods] = normalizeKeyAndMods(rawName, rawMods);
  const key = KEY_ALIASES[String(name).toLowerCase()] || name;
  const info = CDP_KEYS[key] || [key.length === 1 ? key.toUpperCase().charCodeAt(0) : 0, key.length === 1 ? key : ""];
  const code = CDP_KEYS[key] ? (key === " " ? "Space" : key) : (/^[a-z]$/i.test(key) ? "Key" + key.toUpperCase() : key);
  const m = (mods & 1 ? 8 : 0) | (mods & 2 ? 2 : 0) | (mods & 4 ? 1 : 0) | (mods & 8 ? 4 : 0);
  const text = (m | 8) === 8 ? info[1] : "";
  const commands = [];
  if ((mods & 8) && !(mods & 6)) {
    const low = key.toLowerCase();
    if (low === "a" && !(mods & 1)) commands.push("selectAll");
    else if (low === "c" && !(mods & 1)) commands.push("copy");
    else if (low === "x" && !(mods & 1)) commands.push("cut");
    else if (low === "v") commands.push((mods & 1) ? "pasteAndMatchStyle" : "paste");
    else if (low === "z") commands.push((mods & 1) ? "redo" : "undo");
    else if (low === "b" && !(mods & 1)) commands.push("toggleBold");
    else if (low === "i" && !(mods & 1)) commands.push("toggleItalic");
    else if (low === "u" && !(mods & 1)) commands.push("toggleUnderline");
  }
  const down = { type: text ? "keyDown" : "rawKeyDown", key, code, windowsVirtualKeyCode: info[0], modifiers: m, text };
  if (commands.length) down.commands = commands;
  await cdp(tabId, "Input.dispatchKeyEvent", down);
  await cdp(tabId, "Input.dispatchKeyEvent", { type: "keyUp", key, code, windowsVirtualKeyCode: info[0], modifiers: m });
}

async function cdpClick(tabId, x, y, step) {
  const button = step.right ? "right" : "left";
  await cdp(tabId, "Emulation.setFocusEmulationEnabled", { enabled: true });
  await cdp(tabId, "Input.dispatchMouseEvent", { type: "mouseMoved", x, y });
  for (let c = 1; c <= (step.double ? 2 : 1); c++) {
    await cdp(tabId, "Input.dispatchMouseEvent", { type: "mousePressed", x, y, button, clickCount: c });
    await cdp(tabId, "Input.dispatchMouseEvent", { type: "mouseReleased", x, y, button, clickCount: c });
  }
}

// ── Commands ──

// Parses both main-frame refs ("@e12" -> {frameId:0, sel:'[data-diri-ref="e12"]'})
// and cross-origin iframe refs ("@f42e3" -> {frameId:42, sel:'[data-diri-ref="e3"]'}).
function parseRef(ref) {
  if (!ref) return { frameId: 0, sel: "" };
  const r = String(ref).replace(/^@/, "");
  const fm = /^f(\d+)e(\d+)$/.exec(r);
  if (fm) return { frameId: Number(fm[1]), sel: `[data-diri-ref="e${fm[2]}"]` };
  if (/^e\d+$/.test(r)) return { frameId: 0, sel: `[data-diri-ref="${r}"]` };
  return { frameId: 0, sel: "" };
}

function refSel(ref) {
  return parseRef(ref).sel;
}

async function snapshotOf(tabId, once = false) {
  try {
    const results = await timed(tabId, "script", async () => {
      const target = { tabId, allFrames: true };
      const p = chrome.scripting.executeScript({ target, func: pageSnapshot }).then(async (res) => {
        if (!(res || []).some((r) => r && r.result === NO_CONTROLS)) return res;
        await chrome.scripting.executeScript({ target, files: ["controls.js"] });
        return await chrome.scripting.executeScript({ target, func: pageSnapshot });
      });
      const res = await withTimeout(p, 6000, RUN_TIMEOUT);
      if (res === RUN_TIMEOUT) throw fail("script_timeout", "page script timed out");
      return res || [];
    });
    let main = "";
    const extras = [];
    for (const r of results) {
      if (!r || !r.result) continue;
      if (r.frameId === 0 && typeof r.result === "string") {
        main = r.result;
      } else if (r.frameId > 0 && typeof r.result === "object" && r.result.xorigin && Array.isArray(r.result.lines) && r.result.lines.length) {
        const fid = r.frameId;
        extras.push(`[iframe f${fid} | ${r.result.origin || ""}]`);
        for (const ln of r.result.lines) {
          extras.push(String(ln).replace(/@(e\d+)\b/g, `@f${fid}$1`));
        }
      }
    }
    if (!main) {
      const tab = await chrome.tabs.get(tabId).catch(() => null);
      if (tab && tab.url && /\.pdf(\?|#|$)/i.test(tab.url)) {
        return `${tab.title || "PDF"}\n${tab.url}\n__DIRI_PDF__`;
      }
      return await runSafe(tabId, pageSnapshot);
    }
    return extras.length ? main + "\n" + extras.join("\n") : main;
  } catch (e) {
    if (once) throw e;
    const tab = await chrome.tabs.get(tabId).catch(() => null);
    if (tab && tab.url && /\.pdf(\?|#|$)/i.test(tab.url)) {
      return `${tab.title || "PDF"}\n${tab.url}\n__DIRI_PDF__`;
    }
    return await runSafe(tabId, pageSnapshot);
  }
}

// What the page started that a DOM change would not show: requests, socket messages, late timers.
// Same-origin frames count too: the click may have been in one.
function pageStarted() {
  if (!window.__diriT) return null;
  const out = { sent: 0, later: 0, open: [], soon: [] };
  const add = (w, at) => {
    let T = null;
    try { T = w.__diriT; } catch { return; }
    if (T) {
      out.sent += T.rid + (T.ws || 0);
      out.later += T.long || 0;
      for (const rid of T.reqs.keys()) if (!(T.side && T.side.has(rid))) out.open.push(at + rid);
      for (const id of T.q.keys()) out.soon.push(at + id);
    }
    for (let i = 0; i < w.length && i < 20; i++) add(w[i], at + i + ".");
  };
  add(window, "");
  return out;
}

const CLICK_WATCH_MS = 350; // how long a click has to show an effect
const CLICK_WAIT_MS = 2000; // and when it left a request or a short timer running

// Waits for the watched click to show an effect. Returns "changed", "pressed", "none", or "busy"
// when nothing shows but the click may have started something.
function clickEffect(tabId, before, watchMs = CLICK_WATCH_MS) {
  return timed(tabId, "click", () => clickEffectRaw(tabId, before, watchMs));
}

async function clickEffectRaw(tabId, before, watchMs) {
  const t0 = performance.now();
  let own = null; // timers this click left behind
  for (;;) {
    let tab, seen, now;
    try {
      // Sent together; a frame runs its scripts in the order they were asked for.
      [tab, now, , seen] = await Promise.all([
        chrome.tabs.get(tabId),
        run(tabId, pageStarted, [], "MAIN", 1000),
        run(tabId, pagePump, [], "MAIN", 1000),
        run(tabId, () => (window.__diriProbe ? window.__diriProbe.read() : "changed"), [], "ISOLATED", 1000),
      ]);
      if (tab.status !== "complete" || (spawnedBy.get(tabId) || []).length > before.spawned) return "changed";
      if (own === null && before.page && now) own = now.soon.filter((id) => !before.page.soon.includes(id));
    } catch {
      return "changed"; // the document went away, or a dialog holds it
    }
    if (!seen || seen === "changed") return "changed";
    const ms = performance.now() - t0;
    const sent = !!(before.page && now && now.sent > before.page.sent);
    // Its own requests only: chat and mail apps keep one open for as long as the page lives.
    const waiting = (sent && now.open.some((id) => !before.page.open.includes(id))) || (own || []).some((id) => now && now.soon.includes(id));
    if (ms >= CLICK_WAIT_MS || (ms >= watchMs && !waiting)) {
      return sent || waiting || (before.page && now && now.later > before.page.later) ? "busy" : seen;
    }
    await sleep(ms < 60 ? 10 : 30);
  }
}

// A page can ignore clicks that did not come from a real mouse, and nothing says so. When a click
// shows no effect at all, it is sent once more as real input; whenever it might have done
// something, it is not. Either way the agent gets a note.
async function followClick(tabId, about, before, step) {
  const stop = () => run(tabId, () => { if (window.__diriProbe) window.__diriProbe.stop(); }, [], "ISOLATED", 1000).catch(() => {});
  try {
    if (about.blind) return "";
    let seen = await clickEffect(tabId, before);
    if (seen === "changed") return "";
    const what = `the click on ${about.name}`;
    if (about.disabled) return `${what} did nothing: it is disabled`;
    const unsure = "It was not repeated in case it worked; if it did not, click again with trusted:true";
    if (seen === "busy") return `${what} showed no change, but the page started a request or a timer. ${unsure}`;
    if (seen === "pressed") return `${what} only changed how it looks itself. ${unsure}`;
    try {
      await attach(tabId);
      // A background tab draws nothing until now, so an effect may have been waiting for a frame.
      await cdp(tabId, "Emulation.setFocusEmulationEnabled", { enabled: true });
      await pause(tabId, "click", 120);
      seen = await clickEffect(tabId, before, 0);
      if (seen !== "none") return `${what} showed no change at first, then the page updated. It was not repeated`;
      const given = !step.ref && !step.role && !step.name;
      const p = await run(tabId, (x, y) => {
        const at = window.__diriProbe.aim(x, y);
        if (at) window.__diriProbe.again();
        return at;
      }, given ? [before.x, before.y] : [null, null]);
      if (!p) return `${what} changed nothing, and something covers it, so it was not repeated`;
      await cdpClick(tabId, p.x, p.y, {});
    } catch (e) {
      return `${what} changed nothing, and it could not be repeated as real input (${(e && e.message) || e})`;
    }
    seen = await clickEffect(tabId, Object.assign({}, before, { page: await run(tabId, pageStarted, [], "MAIN", 1000).catch(() => null) }));
    if (seen === "none") return `${what} changed nothing, also when repeated as real input`;
    return `${what} changed nothing, so it was repeated once as real input${seen === "changed" ? ", and the page changed" : ""}`;
  } finally {
    await stop();
  }
}

async function goBackTab(tabId) {
  const beforeUrl = (await chrome.tabs.get(tabId).catch(() => null))?.url || "";
  try {
    await chrome.tabs.goBack(tabId);
  } catch (e) {
    // Fallback for SPA pushState / GitHub Turbo / React Router / Next.js navigations
    // where chrome.tabs.goBack throws "Cannot find a next page in history."
    const res = await run(tabId, () => {
      const len = window.history.length;
      if (len > 1) {
        window.history.back();
        return { ok: true, len };
      }
      return { ok: false, len };
    }).catch(() => ({ ok: false, len: 0 }));
    if (!res || !res.ok) throw e;
  }
  const deadline = Date.now() + 2500;
  while (Date.now() < deadline) {
    const cur = await chrome.tabs.get(tabId).catch(() => null);
    if (!cur) break;
    if (cur.status === "loading") {
      await waitLoad(tabId, 8000);
      break;
    }
    if (cur.url && cur.url !== beforeUrl) break;
    await sleep(25);
  }
  await settle(tabId, 3000, 100);
}

// Extracts normalized [0..1] DOM nodes (matching AB_SCENE_NODES_JS) for the Unified Cross-Modal Scene Graph.
function pageSceneNodes() {
  const vw = Math.max(window.innerWidth || 1280, 1);
  const vh = Math.max(window.innerHeight || 900, 1);
  const INTER = 'a[href],button,input:not([type=hidden]),select,textarea,summary,[role=button],[role=link],[role=tab],[role=checkbox],[role=radio],[role=menuitem],[role=option],[role=switch],[role=combobox],[role=textbox],[role=searchbox],[role=gridcell],[role=columnheader],[contenteditable=""],[contenteditable=true],[draggable=true],[data-diri-ref]';
  const SKIP = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEMPLATE: 1, HEAD: 1, META: 1, LINK: 1, SVG: 1, PATH: 1, DEFS: 1 };
  const clean = (s) => (s || '').replace(/\s+/g, ' ').trim();
  const shown = (e) => {
    if (!e || e.id === '__diri_cursor' || e.id === '__diri_cua_cursor' || e.id === '__diri_som') return false;
    const w = (e.ownerDocument && e.ownerDocument.defaultView) || window;
    const cs = w.getComputedStyle(e);
    if (cs.display === 'none' || cs.visibility === 'hidden' || cs.opacity === '0') return false;
    const r = e.getBoundingClientRect();
    return r.width > 1 && r.height > 1 && r.bottom > 0 && r.right > 0 && r.top < vh * 1.2 && r.left < vw * 1.2;
  };
  const kind = (e) => {
    const r = e.getAttribute && e.getAttribute('role');
    if (r) return r.toLowerCase();
    const t = e.tagName;
    if (t === 'A') return 'link';
    if (t === 'BUTTON' || t === 'SUMMARY') return 'button';
    if (t === 'SELECT') return 'select';
    if (t === 'TEXTAREA') return 'textbox';
    if (t === 'INPUT') {
      const ty = (e.type || 'text').toLowerCase();
      if (ty === 'checkbox' || ty === 'radio') return ty;
      if (/^(submit|button|reset|image)$/.test(ty)) return 'button';
      return 'textbox';
    }
    if (t === 'IMG') return 'image';
    if (t === 'TR') return 'row';
    if (t === 'TD' || t === 'TH') return 'cell';
    return e.isContentEditable ? 'textbox' : 'text';
  };
  const lbl = (e) => {
    const a = clean(e.getAttribute && (e.getAttribute('aria-label') || e.getAttribute('title') || e.getAttribute('alt') || e.getAttribute('data-icon') || e.getAttribute('placeholder') || e.getAttribute('name')));
    if (a) return a.slice(0, 120);
    if (e.labels && e.labels[0]) { const lt = clean(e.labels[0].innerText); if (lt) return lt.slice(0, 120); }
    if (e.tagName !== 'INPUT' && e.tagName !== 'TEXTAREA' && e.tagName !== 'SELECT') {
      const tx = clean(e.innerText || e.textContent);
      if (tx) return tx.slice(0, 120);
    }
    return '';
  };
  let nextN = window.__diriRefN || 0;
  const ensureRef = (e) => {
    let r = e.getAttribute && e.getAttribute('data-diri-ref');
    if (!r) { nextN += 1; r = 'e' + nextN; try { e.setAttribute('data-diri-ref', r); } catch {} }
    return r;
  };
  const out = [];
  const seen = new WeakSet();
  const scan = (root, ox, oy) => {
    if (!root || out.length >= 420) return;
    for (const el of root.querySelectorAll('*')) {
      if (out.length >= 420) break;
      if (seen.has(el) || SKIP[el.tagName] || !shown(el)) continue;
      const isInter = !!(el.matches && el.matches(INTER));
      const isLeafText = !isInter && (el.childElementCount === 0 || (/^(H[1-6]|LABEL|SPAN|P|TD|TH|LI|DT|DD|FIGCAPTION|SECTION|ARTICLE|DIALOG|STRONG|B)$/.test(el.tagName) && el.childElementCount <= 4));
      const isContainer = !isInter && (el.getAttribute('role') === 'dialog' || el.getAttribute('role') === 'region' || el.getAttribute('aria-modal') === 'true' || el.hasAttribute('data-col') || el.hasAttribute('data-droppable') || el.hasAttribute('data-lane') || el.tagName === 'DIALOG' || (el.classList && (el.classList.contains('col') || el.classList.contains('column') || el.classList.contains('lane') || el.classList.contains('droppable'))));
      if (isInter || isLeafText || isContainer) {
        const l = isContainer ? clean(el.getAttribute('aria-label') || el.getAttribute('data-col') || (el.querySelector && el.querySelector('h1,h2,h3,h4,strong,[data-col-title]') && el.querySelector('h1,h2,h3,h4,strong,[data-col-title]').innerText) || '') : lbl(el);
        const val = (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') ? clean(String(el.value || '')).slice(0, 80) : '';
        if (isInter || l.length > 0) {
          seen.add(el);
          const r = el.getBoundingClientRect();
          const ref = isInter ? ensureRef(el) : (el.getAttribute('data-diri-ref') || '');
          out.push({ ref, role: kind(el), label: l, value: val, x: +((ox + r.left) / vw).toFixed(4), y: +((oy + r.top) / vh).toFixed(4), w: +(r.width / vw).toFixed(4), h: +(r.height / vh).toFixed(4), i: isInter });
        }
      }
      if (el.shadowRoot) scan(el.shadowRoot, ox, oy);
      if (el.tagName === 'IFRAME') {
        try {
          if (el.contentDocument) {
            const fr = el.getBoundingClientRect();
            scan(el.contentDocument, ox + fr.left + (el.clientLeft || 0), oy + fr.top + (el.clientTop || 0));
          }
        } catch {}
      }
    }
  };
  scan(document, 0, 0);
  window.__diriRefN = nextN;
  return out;
}

// Smooth in-page synthetic PointerEvent + MouseEvent (+ HTML5 DragEvent) drag with zero focus steal.
async function pageSyntheticDrag(gx0, gy0, gx1, gy1, fSel, tSel, modsRaw, durationMs, isDraggable) {
  const findDeep = (root, q) => {
    if (!root || !q) return null;
    const h = root.querySelector && root.querySelector(q);
    if (h) return h;
    for (const el of root.querySelectorAll('*')) {
      if (el.shadowRoot) { const r = findDeep(el.shadowRoot, q); if (r) return r; }
    }
    return null;
  };
  const m = typeof modsRaw === 'number' ? modsRaw : 0;
  const mf = { shiftKey: !!(m & 1), ctrlKey: !!(m & 2), altKey: !!(m & 4), metaKey: !!(m & 8) };
  const src = (fSel && findDeep(document, fSel)) || document.elementFromPoint(gx0, gy0) || document.body;
  const dst = (tSel && findDeep(document, tSel)) || document.elementFromPoint(gx1, gy1) || document.body;
  const isCanvas = !!(src && src.tagName === 'CANVAS');
  const dt = (isDraggable && typeof DataTransfer === 'function') ? new DataTransfer() : undefined;
  const mkPt = (x, y, buttons, pressure) => Object.assign({
    bubbles: true, cancelable: true, composed: true, view: window,
    pointerId: 1, pointerType: 'mouse', isPrimary: true, width: 1, height: 1,
    clientX: x, clientY: y,
    pageX: x + window.scrollX, pageY: y + window.scrollY,
    screenX: x, screenY: y,
    button: 0, buttons, pressure,
  }, mf);
  const fire = (el, type, init, Ctor) => {
    if (!el || typeof Ctor !== 'function') return;
    try { el.dispatchEvent(new Ctor(type, init)); } catch {}
  };

  const pHover = mkPt(gx0, gy0, 0, 0);
  fire(src, 'pointerover', pHover, PointerEvent);
  fire(src, 'mouseover', pHover, MouseEvent);
  fire(src, 'pointermove', pHover, PointerEvent);
  fire(src, 'mousemove', pHover, MouseEvent);

  const p0 = mkPt(gx0, gy0, 1, 0.5);
  fire(src, 'pointerdown', p0, PointerEvent);
  fire(src, 'mousedown', p0, MouseEvent);
  if (isDraggable && typeof DragEvent === 'function') {
    fire(src, 'dragstart', Object.assign({ dataTransfer: dt }, p0), DragEvent);
  }

  const dist = Math.hypot(gx1 - gx0, gy1 - gy0);
  const steps = Math.max(8, Math.min(18, Math.round(dist / 24)));
  // MessageChannel yields a real macrotask to React/canvas listeners without hitting
  // Chromium's 1000ms background-tab setTimeout clamp (~0.1ms/step vs 1000ms/step!).
  const yieldTick = () => new Promise((resolve) => {
    try {
      const mc = new MessageChannel();
      mc.port1.onmessage = () => resolve();
      mc.port2.postMessage(0);
    } catch {
      Promise.resolve().then(resolve);
    }
  });
  await yieldTick();
  for (let i = 1; i <= steps; i++) {
    const t = i / steps;
    const e = t * t * (3 - 2 * t);
    const cx = gx0 + (gx1 - gx0) * e;
    const cy = gy0 + (gy1 - gy0) * e;
    const pm = mkPt(cx, cy, 1, 0.5);
    const over = isCanvas ? src : (document.elementFromPoint(cx, cy) || dst || src);
    fire(over, 'pointermove', pm, PointerEvent);
    fire(over, 'mousemove', pm, MouseEvent);
    if (isDraggable && typeof DragEvent === 'function') {
      fire(over, 'dragover', Object.assign({ dataTransfer: dt }, pm), DragEvent);
    }
    await yieldTick();
  }

  const p1 = mkPt(gx1, gy1, 0, 0);
  const finalDst = isCanvas ? src : (document.elementFromPoint(gx1, gy1) || dst || src);
  if (isDraggable && typeof DragEvent === 'function') {
    fire(finalDst, 'dragenter', Object.assign({ dataTransfer: dt }, p1), DragEvent);
    fire(finalDst, 'dragover', Object.assign({ dataTransfer: dt }, p1), DragEvent);
    fire(finalDst, 'drop', Object.assign({ dataTransfer: dt }, p1), DragEvent);
    fire(src, 'dragend', Object.assign({ dataTransfer: dt }, p1), DragEvent);
  }
  fire(finalDst, 'pointerup', p1, PointerEvent);
  fire(finalDst, 'mouseup', p1, MouseEvent);
  return { ok: true };
}

// Zero-copy in-page batched execution engine: runs a contiguous run of canvas drags,
// scrolls, keys, clicks, and fills inside ONE single script injection at native
// requestAnimationFrame (visible) / unthrottled MessageChannel (background) speed,
// recording a lightweight MutationObserver DOM delta with zero focus steals.
async function pageRunBatch(steps) {
  const vw = Math.max(window.innerWidth || 1280, 1);
  const vh = Math.max(window.innerHeight || 800, 1);
  const clean = (s) => (s || '').replace(/\s+/g, ' ').trim();
  const mutations = [];
  const mutSeen = new Set();
  const pushMut = (line) => {
    if (!line || mutations.length >= 40 || mutSeen.has(line)) return;
    mutSeen.add(line);
    mutations.push(line);
  };
  let mo = null;
  const recordMut = (recs) => {
    for (const r of recs || []) {
      if (mutations.length >= 40) break;
      if (r.type === 'childList') {
        for (const n of r.addedNodes || []) {
          if (n.nodeType === 1 && n.id && n.id.startsWith('__diri')) continue;
          const tx = clean(n.innerText || n.textContent || '').slice(0, 80);
          if (tx) pushMut('+ ' + tx);
        }
        for (const n of r.removedNodes || []) {
          if (n.nodeType === 1 && n.id && n.id.startsWith('__diri')) continue;
          const tx = clean(n.innerText || n.textContent || '').slice(0, 80);
          if (tx) pushMut('- ' + tx);
        }
      } else if (r.type === 'characterData') {
        const tx = clean(r.target && r.target.data).slice(0, 80);
        if (tx) pushMut('~ ' + tx);
      } else if (r.type === 'attributes' && r.target && r.target.nodeType === 1) {
        if (r.target.id && r.target.id.startsWith('__diri')) continue;
        const val = clean(r.target.getAttribute(r.attributeName) || '').slice(0, 50);
        const lbl = clean(r.target.getAttribute('aria-label') || r.target.innerText || r.target.tagName).slice(0, 40);
        if (lbl) pushMut(`~ ${lbl} [${r.attributeName}=${val}]`);
      }
    }
  };
  try {
    if (typeof MutationObserver === 'function' && (document.body || document.documentElement)) {
      mo = new MutationObserver(recordMut);
      mo.observe(document.body || document.documentElement, {
        childList: true, subtree: true, characterData: true, attributes: true,
        attributeFilter: ['class', 'aria-label', 'aria-checked', 'aria-expanded', 'value', 'disabled', 'hidden'],
      });
    }
  } catch {}

  const yieldTick = () => new Promise((resolve) => {
    if (document.visibilityState === 'visible' && typeof requestAnimationFrame === 'function') {
      let done = false;
      const fin = () => { if (!done) { done = true; resolve(); } };
      requestAnimationFrame(fin);
      try { const mc = new MessageChannel(); mc.port1.onmessage = fin; mc.port2.postMessage(0); } catch {}
      return;
    }
    try {
      const mc = new MessageChannel();
      mc.port1.onmessage = () => resolve();
      mc.port2.postMessage(0);
    } catch {
      Promise.resolve().then(resolve);
    }
  });

  const findDeep = (root, q) => {
    if (!root || !q) return null;
    const h = root.querySelector && root.querySelector(q);
    if (h) return h;
    for (const el of root.querySelectorAll('*')) {
      if (el.shadowRoot) { const r = findDeep(el.shadowRoot, q); if (r) return r; }
    }
    return null;
  };
  const parseMods = (rawName, rawMods) => {
    const tok = (s) => {
      const l = String(s || '').trim().toLowerCase();
      if (l === 'shift') return 1;
      if (l === 'ctrl' || l === 'control') return 2;
      if (l === 'alt' || l === 'opt' || l === 'option') return 4;
      if (l === 'cmd' || l === 'command' || l === 'meta' || l === 'super') return 8;
      return 0;
    };
    let m = typeof rawMods === 'number' ? rawMods : 0;
    if (Array.isArray(rawMods)) { for (const x of rawMods) m |= tok(x); }
    else if (typeof rawMods === 'string') { for (const x of rawMods.split('+')) m |= tok(x); }
    let nm = String(rawName || 'Enter');
    if (nm.includes('+') && nm.length > 1) {
      const ps = nm.split('+');
      let pm = 0, ok = ps.length >= 2 && ps[ps.length - 1].length > 0;
      for (let i = 0; i < ps.length - 1; i++) { const b = tok(ps[i]); if (!b) { ok = false; break; } pm |= b; }
      if (ok) { m |= pm; nm = ps[ps.length - 1]; }
    }
    return [nm, m];
  };
  const keyMeta = (nm) => {
    const map = {
      Enter: ['Enter', 'Enter', 13], Return: ['Enter', 'Enter', 13],
      Escape: ['Escape', 'Escape', 27], Esc: ['Escape', 'Escape', 27],
      Backspace: ['Backspace', 'Backspace', 8], Delete: ['Delete', 'Delete', 46],
      Tab: ['Tab', 'Tab', 9], Space: [' ', 'Space', 32],
      ArrowUp: ['ArrowUp', 'ArrowUp', 38], ArrowDown: ['ArrowDown', 'ArrowDown', 40],
      ArrowLeft: ['ArrowLeft', 'ArrowLeft', 37], ArrowRight: ['ArrowRight', 'ArrowRight', 39],
    };
    if (map[nm]) return { key: map[nm][0], code: map[nm][1], keyCode: map[nm][2] };
    if (nm.length === 1) {
      const u = nm.toUpperCase();
      const isAlpha = u >= 'A' && u <= 'Z';
      const isDigit = u >= '0' && u <= '9';
      return { key: nm, code: isAlpha ? ('Key' + u) : (isDigit ? ('Digit' + u) : ''), keyCode: u.charCodeAt(0) };
    }
    return { key: nm, code: nm, keyCode: 0 };
  };
  const setNativeVal = (el, val) => {
    const proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
    const desc = Object.getOwnPropertyDescriptor(proto, 'value');
    if (desc && desc.set) desc.set.call(el, val);
    else el.value = val;
  };
  const fire = (el, type, init, Ctor) => {
    if (!el || typeof Ctor !== 'function') return true;
    try { return el.dispatchEvent(new Ctor(type, init)); } catch { return true; }
  };
  const mkPt = (x, y, buttons, pressure, mf) => Object.assign({
    bubbles: true, cancelable: true, composed: true, view: window,
    pointerId: 1, pointerType: 'mouse', isPrimary: true, width: 1, height: 1,
    clientX: x, clientY: y,
    pageX: x + window.scrollX, pageY: y + window.scrollY,
    screenX: x, screenY: y,
    button: 0, buttons, pressure,
  }, mf || {});

  let executed = 0;
  let error = '';
  let lastCursor = null;
  let lastEditEl = null;

  try {
    for (const step of steps) {
      const op = String(step.op || step.action || '').toLowerCase();
      if (op === 'wait') {
        await yieldTick();
        executed++;
        continue;
      }
      if (op === 'scroll' || op === 'swipe') {
        const dx = op === 'swipe' ? ((step.x0 ?? 0.5) - (step.x1 ?? 0.5)) * vw : (step.dx || 0);
        const dy = op === 'swipe' ? ((step.y0 ?? 0.7) - (step.y1 ?? 0.3)) * vh : (step.dy !== undefined ? step.dy : (dx === 0 ? 600 : 0));
        const refSel = step.ref ? `[data-diri-ref="${String(step.ref).replace(/^@/, '')}"]` : '';
        const target = refSel ? findDeep(document, refSel) : null;
        if (target && typeof target.scrollBy === 'function') target.scrollBy(dx, dy);
        else window.scrollBy(dx, dy);
        await yieldTick();
        executed++;
        continue;
      }
      if (op === 'scroll_to_top') {
        window.scrollTo(0, 0);
        await yieldTick();
        executed++;
        continue;
      }
      if (op === 'scroll_to') {
        const refSel = step.ref ? `[data-diri-ref="${String(step.ref).replace(/^@/, '')}"]` : '';
        const el = refSel ? findDeep(document, refSel) : null;
        if (el && el.scrollIntoView) el.scrollIntoView({ block: 'center', inline: 'center' });
        await yieldTick();
        executed++;
        continue;
      }
      if (op === 'click') {
        const refSel = step.ref ? `[data-diri-ref="${String(step.ref).replace(/^@/, '')}"]` : '';
        let el = refSel ? findDeep(document, refSel) : null;
        let cx = 0, cy = 0;
        if (el) {
          const r = el.getBoundingClientRect();
          cx = r.left + r.width / 2; cy = r.top + r.height / 2;
        } else {
          const rx = step.x ?? 0.5, ry = step.y ?? 0.5;
          cx = rx > 1 ? rx : rx * vw;
          cy = ry > 1 ? ry : ry * vh;
          el = document.elementFromPoint(cx, cy) || document.body;
        }
        const p0 = mkPt(cx, cy, 1, 0.5);
        const p1 = mkPt(cx, cy, 0, 0);
        fire(el, 'pointerover', p1, PointerEvent);
        fire(el, 'pointermove', p1, PointerEvent);
        fire(el, 'pointerdown', p0, PointerEvent);
        fire(el, 'mousedown', p0, MouseEvent);
        if (el.focus) try { el.focus({ preventScroll: true }); } catch {}
        fire(el, 'pointerup', p1, PointerEvent);
        fire(el, 'mouseup', p1, MouseEvent);
        fire(el, 'click', p1, MouseEvent);
        if (step.double) {
          const d0 = Object.assign({ detail: 2 }, p0), d1 = Object.assign({ detail: 2 }, p1);
          fire(el, 'pointerdown', d0, PointerEvent); fire(el, 'mousedown', d0, MouseEvent);
          fire(el, 'pointerup', d1, PointerEvent); fire(el, 'mouseup', d1, MouseEvent);
          fire(el, 'click', d1, MouseEvent); fire(el, 'dblclick', d1, MouseEvent);
        }
        lastCursor = { x: cx, y: cy, vw, vh };
        await yieldTick();
        executed++;
        continue;
      }
      if (op === 'key' || op === 'press') {
        const [nm, mods] = parseMods(step.key || 'Enter', step.mods || 0);
        const km = keyMeta(nm);
        const mf = { shiftKey: !!(mods & 1), ctrlKey: !!(mods & 2), altKey: !!(mods & 4), metaKey: !!(mods & 8) };
        const ae = document.activeElement;
        const t = (lastEditEl && lastEditEl.isConnected && (!ae || ae === document.body || ae === document.documentElement))
          ? lastEditEl
          : (ae || document.body || document.documentElement);
        const init = Object.assign({ bubbles: true, cancelable: true, composed: true, view: window, key: km.key, code: km.code, keyCode: km.keyCode, which: km.keyCode }, mf);
        fire(t, 'keydown', init, KeyboardEvent);
        if (km.key.length === 1 && !(mods & 14)) fire(t, 'keypress', init, KeyboardEvent);
        fire(t, 'keyup', init, KeyboardEvent);
        if (km.key === 'Escape' && lastEditEl && lastEditEl.isConnected) {
          if (typeof lastEditEl.blur === 'function') try { lastEditEl.blur(); } catch {}
          fire(lastEditEl, 'blur', { bubbles: false }, FocusEvent);
          lastEditEl = null;
        }
        await yieldTick();
        executed++;
        continue;
      }
      if (op === 'drag') {
        const fSel = step.from_ref ? `[data-diri-ref="${String(step.from_ref).replace(/^@/, '')}"]` : (step.ref ? `[data-diri-ref="${String(step.ref).replace(/^@/, '')}"]` : '');
        const tSel = step.to_ref ? `[data-diri-ref="${String(step.to_ref).replace(/^@/, '')}"]` : '';
        const se = fSel ? findDeep(document, fSel) : null;
        const de = tSel ? findDeep(document, tSel) : null;
        const sr = se ? se.getBoundingClientRect() : null;
        const dr = de ? de.getBoundingClientRect() : null;
        const rx0 = step.x0 ?? 0.3, ry0 = step.y0 ?? 0.5;
        let gx0 = rx0 > 1 ? rx0 : rx0 * vw, gy0 = ry0 > 1 ? ry0 : ry0 * vh;
        if (sr) {
          gx0 = sr.left + sr.width * (typeof step.from_x === 'number' ? step.from_x : 0.5);
          gy0 = sr.top + sr.height * (typeof step.from_y === 'number' ? step.from_y : 0.5);
        }
        const rx1 = step.x1 ?? 0.7, ry1 = step.y1 ?? 0.5;
        let gx1 = rx1 > 1 ? rx1 : rx1 * vw, gy1 = ry1 > 1 ? ry1 : ry1 * vh;
        if (dr) {
          gx1 = dr.left + dr.width * (typeof step.to_x === 'number' ? step.to_x : 0.5);
          gy1 = dr.top + dr.height * (typeof step.to_y === 'number' ? step.to_y : 0.5);
        } else if (typeof step.dx === 'number' || typeof step.dy === 'number') {
          gx1 = gx0 + (step.dx || 0); gy1 = gy0 + (step.dy || 0);
        }
        const [, dmods] = parseMods('Enter', step.mods || 0);
        const mf = { shiftKey: !!(dmods & 1), ctrlKey: !!(dmods & 2), altKey: !!(dmods & 4), metaKey: !!(dmods & 8) };
        const src = se || document.elementFromPoint(gx0, gy0) || document.body;
        const dst = de || document.elementFromPoint(gx1, gy1) || document.body;
        const isCanvas = !!(src && src.tagName === 'CANVAS');
        const isDraggable = !!(src && (src.draggable || (src.getAttribute && src.getAttribute('draggable') === 'true')));
        const dt = (isDraggable && typeof DataTransfer === 'function') ? new DataTransfer() : undefined;

        const pHover = mkPt(gx0, gy0, 0, 0, mf);
        fire(src, 'pointerover', pHover, PointerEvent);
        fire(src, 'mouseover', pHover, MouseEvent);
        fire(src, 'pointermove', pHover, PointerEvent);
        fire(src, 'mousemove', pHover, MouseEvent);

        const p0 = mkPt(gx0, gy0, 1, 0.5, mf);
        fire(src, 'pointerdown', p0, PointerEvent);
        fire(src, 'mousedown', p0, MouseEvent);
        if (isDraggable && typeof DragEvent === 'function') {
          fire(src, 'dragstart', Object.assign({ dataTransfer: dt }, p0), DragEvent);
        }
        await yieldTick();
        const dist = Math.hypot(gx1 - gx0, gy1 - gy0);
        const nSteps = Math.max(8, Math.min(18, Math.round(dist / 24)));
        for (let i = 1; i <= nSteps; i++) {
          const t = i / nSteps;
          const e = t * t * (3 - 2 * t);
          const cx = gx0 + (gx1 - gx0) * e, cy = gy0 + (gy1 - gy0) * e;
          const pm = mkPt(cx, cy, 1, 0.5, mf);
          const over = isCanvas ? src : (document.elementFromPoint(cx, cy) || dst || src);
          fire(over, 'pointermove', pm, PointerEvent);
          fire(over, 'mousemove', pm, MouseEvent);
          if (isDraggable && typeof DragEvent === 'function') {
            fire(over, 'dragover', Object.assign({ dataTransfer: dt }, pm), DragEvent);
          }
          await yieldTick();
        }
        const p1 = mkPt(gx1, gy1, 0, 0, mf);
        const finalDst = isCanvas ? src : (document.elementFromPoint(gx1, gy1) || dst || src);
        if (isDraggable && typeof DragEvent === 'function') {
          fire(finalDst, 'dragenter', Object.assign({ dataTransfer: dt }, p1), DragEvent);
          fire(finalDst, 'dragover', Object.assign({ dataTransfer: dt }, p1), DragEvent);
          fire(finalDst, 'drop', Object.assign({ dataTransfer: dt }, p1), DragEvent);
          fire(src, 'dragend', Object.assign({ dataTransfer: dt }, p1), DragEvent);
        }
        fire(finalDst, 'pointerup', p1, PointerEvent);
        fire(finalDst, 'mouseup', p1, MouseEvent);
        lastCursor = { x: gx1, y: gy1, vw, vh };
        await yieldTick();
        executed++;
        continue;
      }
      if (op === 'fill' || op === 'type') {
        const refSel = step.ref ? `[data-diri-ref="${String(step.ref).replace(/^@/, '')}"]` : '';
        let el = refSel ? findDeep(document, refSel) : null;
        // Poll up to 220ms using unthrottled ticks so React/canvas apps (Excalidraw, tldraw,
        // Figma) finish mounting their async <textarea> or contenteditable after a Text-tool click.
        const taDeadline = performance.now() + 260;
        while (!el && !refSel) {
          const wys = document.querySelector('textarea.excalidraw-wysiwyg, .excalidraw-textEditorContainer textarea');
          if (wys) { el = wys; break; }
          const ae = document.activeElement;
          if (ae && (ae.tagName === 'INPUT' || ae.tagName === 'TEXTAREA' || ae.isContentEditable)) {
            el = ae;
            break;
          }
          const cands = document.querySelectorAll('textarea, [contenteditable="true"], [contenteditable=""], [role="textbox"]');
          for (const c of cands) {
            const st = getComputedStyle(c);
            if (st.display !== 'none' && st.visibility !== 'hidden') { el = c; break; }
          }
          if (el) break;
          if (performance.now() >= taDeadline) break;
          await yieldTick();
        }
        const txt = String(step.text || '');
        if (!el) {
          if (op === 'type' && !refSel) {
            const t = document.activeElement || document.body || document.documentElement;
            for (const ch of txt) {
              const km = keyMeta(ch);
              const init = { bubbles: true, cancelable: true, composed: true, view: window, key: km.key, code: km.code, keyCode: km.keyCode, which: km.keyCode };
              fire(t, 'keydown', init, KeyboardEvent);
              fire(t, 'keypress', init, KeyboardEvent);
              fire(t, 'keyup', init, KeyboardEvent);
            }
            await yieldTick();
            executed++;
            continue;
          }
          error = 'not a text field';
          break;
        }
        lastEditEl = el;
        if (el.focus) try { el.focus({ preventScroll: true }); } catch {}
        if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') {
          const nextVal = (op === 'fill') ? txt : ((el.value || '') + txt);
          setNativeVal(el, nextVal);
          fire(el, 'input', { bubbles: true, cancelable: true, inputType: 'insertText', data: txt }, InputEvent);
          fire(el, 'change', { bubbles: true }, Event);
        } else if (el.isContentEditable) {
          if (op === 'fill') el.textContent = txt;
          else document.execCommand('insertText', false, txt);
          fire(el, 'input', { bubbles: true, cancelable: true, inputType: 'insertText', data: txt }, InputEvent);
        }
        await yieldTick();
        executed++;
        continue;
      }
      error = `unsupported batch step: ${op}`;
      break;
    }
  } finally {
    if (mo) {
      try { recordMut(mo.takeRecords()); mo.disconnect(); } catch {}
    }
  }
  return { executed, error, mutations, lastCursor };
}

function isInPageBatchable(step, tabUrl) {
  if (!step || step.trusted || step.optional || step.select_text || step.submit) return false;
  if ((tabUrl || "").includes("docs.google.com/spreadsheets")) return false;
  const parsed = parseRef(step.ref);
  if (parsed.frameId !== 0) return false;
  const op = String(step.op || step.action || "").toLowerCase();
  if (op === "scroll" || op === "scroll_to" || op === "scroll_to_top" || op === "swipe") return true;
  if (op === "wait") {
    const ms = Number(step.ms ?? step.duration_ms ?? 0);
    return !step.text && ms <= 50;
  }
  if (op === "drag") {
    // Only batch drags whose endpoints don't need semantic label lookup in background.js
    return !(step.from_name || step.from_role || step.to_name || step.to_role);
  }
  if (op === "key" || op === "press") {
    const [kn, km] = normalizeKeyAndMods(step.key || "", step.mods || 0);
    const l = kn.toLowerCase();
    if ((l === "c" || l === "x" || l === "v") && ((km & 8) || (km & 2))) return false;
    if (l === "enter" || l === "return") return false;
    return true;
  }
  if (op === "click") {
    return !step.role && !step.name && !step.right;
  }
  if (op === "fill" || op === "type") {
    return !step.role && !step.name && !step.mode;
  }
  return false;
}

async function doStep(tab, msg, step, trusted, batchState) {
  const tabId = tab.id;
  const parsed = parseRef(step.ref);
  const sel = parsed.sel;
  const frameId = parsed.frameId;
  if (step.ref && !sel) return `${step.ref} is not a page ref; use @eN or @f<id>eN from the snapshot`;
  const op = String(step.op || step.action || "").toLowerCase();
  switch (op) {
    case "goto": {
      if (step.url === "back") {
        await goBackTab(tabId);
      } else {
        await chrome.tabs.update(tabId, { url: step.url });
        await waitLoad(tabId, 8000);
        await settle(tabId, 3000, 100);
      }
      return "";
    }
    case "back": {
      await goBackTab(tabId);
      return "";
    }
    case "dialog": {
      await attach(tabId);
      await pageEvents(tabId);
      const accept = step.accept !== false;
      const params = { accept };
      if (typeof step.text === "string" && step.text.length > 0) params.promptText = step.text;
      try {
        await cdp(tabId, "Page.handleJavaScriptDialog", params);
        pendingDialogs.delete(tabId);
      } catch {
        armedDialogs.set(tabId, params);
      }
      return "";
    }
    case "upload": {
      const files = Array.isArray(step.paths) ? step.paths.filter((p) => typeof p === "string" && p.length > 0)
        : (typeof step.path === "string" && step.path.length > 0 ? [step.path] : []);
      const fileData = Array.isArray(step.file_data) ? step.file_data : [];
      if (!files.length && !fileData.length) return "upload requires paths: [\"/abs/path/to/file\"]";

      // Path 1: If target is a contenteditable (e.g. Gmail Message Body) and we have file_data,
      // paste/drop directly into the editor (above any signature/quote!) with zero native OS dialog!
      if (fileData.length > 0 && (sel || step.name)) {
        const directRes = await run(tabId, (s, wantName, fdata) => {
          const findDeep = (root, fn) => {
            if (!root) return null;
            for (const el of (root.querySelectorAll ? root.querySelectorAll('*') : [])) {
              if (fn(el)) return el;
              if (el.shadowRoot) { const h = findDeep(el.shadowRoot, fn); if (h) return h; }
              if (el.tagName === 'IFRAME') { try { if (el.contentDocument) { const h = findDeep(el.contentDocument, fn); if (h) return h; } } catch {} }
            }
            return null;
          };
          const target = s
            ? findDeep(document, (el) => el.matches && el.matches(s))
            : (wantName ? findDeep(document, (el) => el.isContentEditable && ((el.getAttribute('aria-label') || el.getAttribute('title') || '').toLowerCase().includes(wantName))) : null);
          if (!target || !target.isContentEditable) return { handled: false };
          const d = target.ownerDocument || document;
          const w = d.defaultView || window;
          target.focus({ preventScroll: true });
          // Place caret strictly above any signature / quoted reply before pasting inline image.
          const sig = target.querySelector('.gmail_signature_prefix,.gmail_signature,[data-smartmail="gmail_signature"],.gmail_quote,.gmail_extra,blockquote.gmail_quote,blockquote[type="cite"],#AppleMailSignature,#Signature');
          const sl = w.getSelection();
          if (sl) {
            const r = d.createRange();
            if (sig) {
              let b = sig;
              while (b.parentNode && b.parentNode !== target) b = b.parentNode;
              const prev = b.previousSibling;
              if (prev && prev.nodeType === 1 && prev.getAttribute && prev.getAttribute('data-diri-sig-gap') === '1' && prev.previousSibling) {
                r.selectNodeContents(prev.previousSibling);
                r.collapse(false);
              } else {
                r.setStartBefore(b);
                r.collapse(true);
              }
            } else {
              r.selectNodeContents(target);
              r.collapse(false);
            }
            sl.removeAllRanges();
            sl.addRange(r);
          }
          const dt = new DataTransfer();
          for (const fd of fdata) {
            const bin = atob(fd.b64 || '');
            const bytes = new Uint8Array(bin.length);
            for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
            dt.items.add(new File([bytes], fd.name || 'attachment', { type: fd.mime || 'application/octet-stream' }));
          }
          let ok = false;
          try {
            const ev = new ClipboardEvent('paste', { bubbles: true, cancelable: true, composed: true, clipboardData: dt });
            ok = !target.dispatchEvent(ev);
          } catch {}
          if (!ok && typeof DragEvent === 'function') {
            const rc = target.getBoundingClientRect();
            const pt = { bubbles: true, cancelable: true, composed: true, clientX: rc.left + rc.width / 2, clientY: rc.top + rc.height / 2, dataTransfer: dt };
            target.dispatchEvent(new DragEvent('dragenter', pt));
            target.dispatchEvent(new DragEvent('dragover', pt));
            target.dispatchEvent(new DragEvent('drop', pt));
            ok = true;
          }
          return { handled: true, ok };
        }, [sel, String(step.name || "").trim().toLowerCase(), fileData]).catch(() => null);
        if (directRes && directRes.handled) {
          await sleep(250);
          return "";
        }
      }

      // Path 2: Standard <input type="file"> via CDP DOM.setFileInputFiles (zero OS dialog).
      await attach(tabId);
      await cdp(tabId, "DOM.getDocument", { depth: 0 });
      const expr = `(() => {
        const sel = ${JSON.stringify(sel)};
        const wantName = ${JSON.stringify(String(step.name || "").trim().toLowerCase())};
        const findDeep = (root, fn) => {
          if (!root) return null;
          const all = root.querySelectorAll ? root.querySelectorAll('*') : [];
          for (const el of all) {
            if (fn(el)) return el;
            if (el.shadowRoot) { const h = findDeep(el.shadowRoot, fn); if (h) return h; }
            if (el.tagName === 'IFRAME') { try { if (el.contentDocument) { const h = findDeep(el.contentDocument, fn); if (h) return h; } } catch {} }
          }
          return null;
        };
        const toFileInput = (el) => {
          if (!el) return null;
          if (el.tagName === 'INPUT' && (el.type || '').toLowerCase() === 'file') return el;
          if (el.tagName === 'LABEL' && el.htmlFor) {
            const linked = (el.ownerDocument || document).getElementById(el.htmlFor);
            if (linked && linked.tagName === 'INPUT' && linked.type === 'file') return linked;
          }
          const inside = el.querySelector && el.querySelector('input[type="file"]');
          if (inside) return inside;
          if (el.parentElement) {
            const sib = el.parentElement.querySelector('input[type="file"]');
            if (sib) return sib;
          }
          return null;
        };
        if (sel) {
          const hit = findDeep(document, (el) => el.matches && el.matches(sel));
          const fi = toFileInput(hit);
          if (fi) return fi;
        }
        if (wantName) {
          const hit = findDeep(document, (el) => el.tagName === 'INPUT' && el.type === 'file' && ((el.getAttribute('aria-label') || el.name || el.id || '').toLowerCase().includes(wantName)));
          if (hit) return hit;
        }
        return findDeep(document, (el) => el.tagName === 'INPUT' && el.type === 'file');
      })()`;
      const ev = await cdp(tabId, "Runtime.evaluate", { expression: expr, returnByValue: false });
      const objId = ev && ev.result && ev.result.objectId;
      if (objId) {
        const req = await cdp(tabId, "DOM.requestNode", { objectId: objId });
        if (!req || !req.nodeId) return "could not resolve file input node";
        // Chromium's DOM.setFileInputFiles fires native input/change events; only dispatch synthetic
        // fallback if native change did NOT fire (avoids duplicate attachments in Gmail!).
        await cdp(tabId, "Runtime.callFunctionOn", {
          objectId: objId,
          functionDeclaration: "function(){ this.__diriChg = false; this.addEventListener('change', () => { this.__diriChg = true; }, { once: true }); }",
        }).catch(() => {});
        await cdp(tabId, "DOM.setFileInputFiles", { nodeId: req.nodeId, files });
        await cdp(tabId, "Runtime.callFunctionOn", {
          objectId: objId,
          functionDeclaration: "function(){ if (!this.__diriChg) { this.dispatchEvent(new Event('input', {bubbles:true})); this.dispatchEvent(new Event('change', {bubbles:true})); } delete this.__diriChg; }",
        }).catch(() => {});
        return "";
      }

      // Path 3: Apps like Gmail Compose create <input type="file"> lazily on click; drop files directly
      // onto the active Compose dialog / drop zone / contenteditable via DataTransfer (zero OS dialog!).
      if (fileData.length > 0) {
        const dropRes = await run(tabId, (s, fdata) => {
          const shown = (e) => e && (!e.checkVisibility || e.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true }));
          const target = (s && document.querySelector(s))
            || [...document.querySelectorAll('[role="dialog"],[aria-modal="true"],dialog[open]')].reverse().find(shown)
            || [...document.querySelectorAll('[contenteditable="true"],[role="textbox"]')].reverse().find(shown)
            || document.body;
          if (!target) return { ok: false };
          const dt = new DataTransfer();
          for (const fd of fdata) {
            const bin = atob(fd.b64 || '');
            const bytes = new Uint8Array(bin.length);
            for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
            dt.items.add(new File([bytes], fd.name || 'attachment', { type: fd.mime || 'application/octet-stream' }));
          }
          const rc = target.getBoundingClientRect();
          const pt = { bubbles: true, cancelable: true, composed: true, clientX: rc.left + rc.width / 2, clientY: rc.top + rc.height / 2, dataTransfer: dt };
          target.dispatchEvent(new DragEvent('dragenter', pt));
          target.dispatchEvent(new DragEvent('dragover', pt));
          target.dispatchEvent(new DragEvent('drop', pt));
          return { ok: true };
        }, [sel, fileData]).catch(() => null);
        if (dropRes && dropRes.ok) {
          await sleep(300);
          return "";
        }
      }
      return "no <input type=\"file\"> found on the page";
    }
    case "wait": {
      // The same names, in the same order, as step_wait_ms in src/mcp.odin.
      const ms = [step.duration_ms, step.ms, step.timeout_ms].find((v) => typeof v === "number") || 0;
      if (!step.text) {
        await pause(tabId, "wait", Math.min(ms || 80, 10000));
        return "";
      }
      const limit = ms > 80 ? ms : 5000;
      return await timed(tabId, "wait", async () => {
        const t0 = performance.now();
        while (performance.now() - t0 < limit) {
          try {
            const r = await run(tabId, pageStep, [{ op: "text", text: step.text }, ""]);
            if (r && r.has) return "";
          } catch {}
          await sleep(50);
        }
        return `"${step.text}" did not appear within ${limit} ms`;
      });
    }
  }
  if (step.op === "select_text") {
    const needle = step.select_text || step.find || step.text || "";
    const repl = step.replace !== undefined
      ? step.replace
      : ((step.find && step.text && step.text !== needle) ? step.text : "");
    step = Object.assign({}, step, { op: "fill", select_text: needle, text: repl });
  } else if (step.op === "patch_text") {
    const needle = step.find_text || step.find || "";
    const repl = step.replace_text !== undefined ? step.replace_text : (step.replace || "");
    const occ = step.occurrence !== undefined ? step.occurrence : (step.nth || 0);
    step = Object.assign({}, step, { op: "fill", select_text: needle, text: repl, nth: occ });
  } else if (step.op === "jump_to") {
    step = Object.assign({}, step, { op: "scroll_to" });
  } else if (step.op === "pinch" || step.op === "rotate" || step.op === "smart_zoom" || step.op === "smartzoom") {
    step = Object.assign({}, step, { op: "gesture", gesture: step.op === "smartzoom" ? "smart_zoom" : step.op });
  }
  if (step.op === "gesture") {
    const gkind = String(step.gesture || step.kind || step.type || "pinch").trim().toLowerCase();
    const geom = await runSafe(tabId, (s, rx, ry) => {
      const vw = window.innerWidth || 1280, vh = window.innerHeight || 800;
      let cx = (typeof rx === "number" ? rx : 0.5), cy = (typeof ry === "number" ? ry : 0.5);
      cx = cx > 1 ? cx : cx * vw;
      cy = cy > 1 ? cy : cy * vh;
      if (s) {
        const el = document.querySelector(s);
        if (el) {
          const rc = el.getBoundingClientRect();
          if (rc.width > 0 && rc.height > 0) {
            cx = rc.left + rc.width * 0.5;
            cy = rc.top + rc.height * 0.5;
          }
        }
      }
      return { x: Math.round(cx), y: Math.round(cy), vw, vh };
    }, [sel || "", typeof step.x === "number" ? step.x : 0.5, typeof step.y === "number" ? step.y : 0.5]);
    const gx = geom ? geom.x : 640;
    const gy = geom ? geom.y : 400;
    const steps = Math.max(1, Math.min(60, Number(step.steps || 12)));
    const durMs = Math.max(16, Math.min(5000, Number(step.duration_ms ?? step.ms ?? 220)));
    await attach(tabId);
    if (gkind === "pinch" || gkind === "magnify" || gkind === "zoom" || gkind === "smart_zoom" || gkind === "smartzoom" || gkind === "smart_magnify") {
      let delta = 0.25;
      if (gkind.startsWith("smart")) {
        delta = 0.5;
      } else if (typeof step.magnification === "number") {
        delta = step.magnification;
      } else if (typeof step.delta === "number") {
        delta = step.delta;
      } else if (typeof step.value === "number") {
        delta = step.value;
      } else if (typeof step.scale === "number") {
        delta = step.scale - 1.0;
      }
      const scaleFactor = Math.max(0.1, Math.min(10.0, 1.0 + delta));
      let pinched = false;
      try {
        await cdp(tabId, "Input.synthesizePinchGesture", {
          x: gx,
          y: gy,
          scaleFactor,
          relativeSpeed: Math.max(100, Math.round(800 * (220 / durMs))),
          gestureSourceType: "default",
        });
        pinched = true;
      } catch {}
      if (!pinched) {
        const totalDy = -delta * 240;
        let prevS = 0;
        for (let i = 1; i <= steps; i++) {
          const t = i / steps;
          const s = t * t * (3 - 2 * t);
          const w = s - prevS;
          prevS = s;
          await cdp(tabId, "Input.dispatchMouseEvent", {
            type: "mouseWheel",
            x: gx,
            y: gy,
            deltaX: 0,
            deltaY: totalDy * w,
            modifiers: 2, // Ctrl+wheel zoom for canvas apps (Excalidraw/Figma/Maps)
          });
          if (i < steps) await pause(tabId, "input", Math.max(4, Math.round(durMs / steps)));
        }
      }
      return "";
    }
    if (gkind === "pan" || gkind === "swipe") {
      const dx = Number(step.dx || 0);
      const dy = Number(step.dy || 0);
      const scale = (gkind === "swipe" && Math.abs(dx) <= 2 && Math.abs(dy) <= 2) ? 320 : 1;
      const tdx = dx * scale;
      const tdy = dy * scale;
      let prevS = 0;
      for (let i = 1; i <= steps; i++) {
        const t = i / steps;
        const s = t * t * (3 - 2 * t);
        const w = s - prevS;
        prevS = s;
        await cdp(tabId, "Input.dispatchMouseEvent", {
          type: "mouseWheel",
          x: gx,
          y: gy,
          deltaX: tdx * w,
          deltaY: tdy * w,
        });
        if (i < steps) await pause(tabId, "input", Math.max(4, Math.round(durMs / steps)));
      }
      return "";
    }
    if (gkind === "rotate") {
      const deg = Number(step.degrees ?? step.angle ?? step.delta ?? step.value ?? 45);
      await runSafe(tabId, (x, y, rotation) => {
        const el = document.elementFromPoint(x, y) || document.body;
        if (!el) return;
        for (const evName of ["gesturestart", "gesturechange", "gestureend"]) {
          try {
            const ev = new CustomEvent(evName, { bubbles: true, cancelable: true, detail: { rotation: evName === "gesturestart" ? 0 : rotation } });
            el.dispatchEvent(ev);
          } catch {}
        }
      }, [gx, gy, deg]);
      return "";
    }
    return `unsupported browser gesture ${JSON.stringify(gkind)}`;
  }
  const isFill = step.op === "fill" || step.op === "type";
  const isKey = step.op === "key" || step.op === "press";
  const hasSem = !!(step.role || step.name);
  const point = step.op === "click" || isFill || step.op === "hover" || step.op === "select" || step.op === "clear" || (step.op === "scroll" && (sel || hasSem));
  const cursorMode = (isFill || step.op === "clear") ? "typing" : ((step.op === "drag" || step.op === "swipe") ? "grab" : "arrow");
  let at = null;
  if (point && frameId === 0) {
    const prevCur = tabCursors.get(tabId) || null;
    const wt0 = performance.now();
    let rewarmedHover = false;
    const fpMode = (msg.fast_path === "guard" || msg.fast_path === "shadow") ? msg.fast_path : "";
    const fpRef = sel && step.ref ? String(step.ref).replace(/^@/, "") : "";
    while (true) {
      at = await runSafe(tabId, pageCursor, [sel, step.x ?? 0.5, step.y ?? 0.5, msg.tint || "", msg.who || "", step.op === "click", cursorMode, step.role || "", step.name || "", step.nth || 0, prevCur, step.op === "hover", fpMode, fpRef]);
      if (at && at.guardRefused) {
        if (batchState && batchState.guard) {
          batchState.guard.checks += 1;
          batchState.guard.refused = true;
          batchState.guard.reason = at.reason || "gone";
          batchState.guard.detail = at.detail || "target changed";
          batchState.guard.region = at.region || "";
          batchState.guard.ref = at.ref || ("@" + fpRef);
        }
        return `target_changed (${at.reason || "gone"}) ${at.ref || ("@" + fpRef)}: ${at.detail || "target changed"}`;
      }
      if (!at || !at.missing) break;
      // If a button is inside a CSS :hover toolbar from the previous turn (e.g. Slack/Discord
      // Reply in thread / Add reaction), re-warm the last hover point via CDP mouseMoved once!
      if (!rewarmedHover && step.op !== "hover") {
        const lh = tabHover.get(tabId);
        if (lh && (Date.now() - lh.ts) < 15000) {
          rewarmedHover = true;
          try {
            await attach(tabId);
            await cdp(tabId, "Emulation.setFocusEmulationEnabled", { enabled: true });
            await cdp(tabId, "Input.dispatchMouseEvent", { type: "mouseMoved", x: lh.x, y: lh.y });
            await pause(tabId, "input", 40);
            continue;
          } catch {}
        }
      }
      if (performance.now() - wt0 >= 1500) {
        return sel
          ? `@${String(step.ref).replace(/^@/, "")} is not on the page any more; read the page again`
          : `no element matches role=${JSON.stringify(step.role || "")} name=${JSON.stringify(step.name || "")}`;
      }
      await pause(tabId, "load", 35);
    }
    if (at && fpMode && fpRef && batchState && batchState.guard) {
      batchState.guard.checks += 1;
      if (at.guardShadow) {
        batchState.guard.shadow_drifted = true;
        batchState.guard.reason = at.guardShadow.reason || "changed";
        batchState.guard.detail = at.guardShadow.detail || "";
        batchState.guard.region = at.guardShadow.region || "";
        batchState.guard.ref = at.guardShadow.ref || ("@" + fpRef);
      }
    }
    if (at && typeof at.x === "number") {
      tabCursors.set(tabId, { x: at.x, y: at.y, nx: at.x / Math.max(at.vw || 1280, 1), ny: at.y / Math.max(at.vh || 800, 1), mode: cursorMode, tint: msg.tint || "", who: msg.who || "" });
    }
  } else if (step.op === "drag" && frameId === 0) {
    const prevCur = tabCursors.get(tabId) || null;
    const fSel = step.from_ref ? `[data-diri-ref="${String(step.from_ref).replace(/^@/, "")}"]` : (sel || "");
    const tSel = step.to_ref ? `[data-diri-ref="${String(step.to_ref).replace(/^@/, "")}"]` : "";
    const geom = await run(tabId, (fS, fRole, fName, fEdge, fFx, fFy, tS, tRole, tName, tFx, tFy, rx0, ry0, rx1, ry1, hasDelta, dx, dy) => {
      const vw = window.innerWidth || 1280, vh = window.innerHeight || 800;
      const clean = (s) => (s || '').replace(/\s+/g, ' ').trim().toLowerCase();
      const shown = (el) => {
        if (!el) return false;
        if (el.checkVisibility) { try { return el.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true }); } catch {} }
        const r = el.getBoundingClientRect(); return r.width > 0 && r.height > 0;
      };
      const findDeep = (root, q) => {
        if (!root || !q) return null;
        const h = root.querySelector && root.querySelector(q);
        if (h) return h;
        for (const el of root.querySelectorAll('*')) {
          if (el.shadowRoot) { const r = findDeep(el.shadowRoot, q); if (r) return r; }
        }
        return null;
      };
      const findByLabel = (role, name) => {
        const nl = clean(name), rl = clean(role);
        if (!nl && !rl) return null;
        const all = [...document.querySelectorAll('a[href],button,input,textarea,select,[role],[tabindex],[draggable="true"],[data-event-id],[data-slot],[class*="event" i]')].filter(shown);
        let best = null, bestSc = -1;
        for (const el of all) {
          const er = clean(el.getAttribute('role') || el.tagName);
          if (rl && !er.includes(rl)) continue;
          const lbl = clean(el.getAttribute('aria-label') || el.getAttribute('title') || el.innerText || el.textContent);
          if (nl && !lbl.includes(nl)) continue;
          let sc = 0;
          if (nl) sc = (lbl === nl) ? 100 : (lbl.startsWith(nl) ? 60 : 25);
          const rc = el.getBoundingClientRect();
          sc -= Math.min(20, Math.log10(Math.max(1, rc.width * rc.height)));
          if (sc > bestSc) { bestSc = sc; best = el; }
        }
        if (best || !nl) return best;
        // Fallback for non-ARIA sortable list rows / kanban cards (SortableJS, dnd-kit, MiniWoB++).
        const SKIP = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEMPLATE: 1, HEAD: 1, META: 1, LINK: 1, SVG: 1, HTML: 1, BODY: 1 };
        let fbBest = null, fbSc = -1e9;
        for (const el of document.querySelectorAll('*')) {
          if (SKIP[el.tagName] || !shown(el)) continue;
          const er = clean(el.getAttribute('role') || el.tagName);
          if (rl && !er.includes(rl)) continue;
          const cur = (getComputedStyle(el).cursor || '');
          if (el.childElementCount > 2 && !/grab|move|pointer/.test(cur)) continue;
          const lbl = clean(el.getAttribute('aria-label') || el.getAttribute('title') || el.innerText || el.textContent);
          if (!lbl || (lbl !== nl && !lbl.includes(nl))) continue;
          const rc = el.getBoundingClientRect();
          const sc = (lbl === nl ? 100 : (lbl.startsWith(nl) ? 60 : 25)) + (/grab|move/.test(cur) ? 15 : 0) - Math.min(25, Math.log10(Math.max(1, rc.width * rc.height)) * 4);
          if (sc > fbSc) { fbSc = sc; fbBest = el; }
        }
        return fbBest;
      };
      const se = fS ? findDeep(document, fS) : findByLabel(fRole, fName);
      const de = tS ? findDeep(document, tS) : findByLabel(tRole, tName);
      if (se && se.scrollIntoView) se.scrollIntoView({ block: 'nearest', inline: 'nearest' });
      const sr = se ? se.getBoundingClientRect() : null;
      const dr = de ? de.getBoundingClientRect() : null;
      let x0 = rx0 > 1 ? rx0 : rx0 * vw, y0 = ry0 > 1 ? ry0 : ry0 * vh;
      if (sr) {
        const ix = Math.min(4, sr.width * 0.25), iy = Math.min(4, sr.height * 0.25);
        x0 = sr.left + sr.width * (typeof fFx === 'number' ? fFx : 0.5);
        y0 = sr.top + sr.height * (typeof fFy === 'number' ? fFy : 0.5);
        if (fEdge === 'top') y0 = sr.top + iy;
        else if (fEdge === 'bottom') y0 = sr.bottom - iy;
        else if (fEdge === 'left') x0 = sr.left + ix;
        else if (fEdge === 'right') x0 = sr.right - ix;
      }
      let x1 = rx1 > 1 ? rx1 : rx1 * vw, y1 = ry1 > 1 ? ry1 : ry1 * vh;
      if (dr) {
        x1 = dr.left + dr.width * (typeof tFx === 'number' ? tFx : 0.5);
        y1 = dr.top + dr.height * (typeof tFy === 'number' ? tFy : 0.5);
      }
      else if (hasDelta) { x1 = x0 + dx; y1 = y0 + dy; }
      const hit = se || document.elementFromPoint(x0, y0);
      const draggable = !!(hit && (hit.draggable || (hit.getAttribute && hit.getAttribute('draggable') === 'true')));
      return { x0, y0, x1, y1, vw, vh, draggable, foundSrc: !!(fS || fRole || fName) ? !!se : true, foundDst: !!(tS || tRole || tName) ? !!de : true };
    }, [
      fSel, step.from_role || step.role || "", step.from_name || step.name || "",
      String(step.from_edge || step.edge || "center").trim().toLowerCase(),
      typeof step.from_x === "number" ? step.from_x : null,
      typeof step.from_y === "number" ? step.from_y : null,
      tSel, step.to_role || "", step.to_name || "",
      typeof step.to_x === "number" ? step.to_x : null,
      typeof step.to_y === "number" ? step.to_y : null,
      step.x0 ?? 0.3, step.y0 ?? 0.5, step.x1 ?? 0.7, step.y1 ?? 0.5,
      typeof step.dx === "number" || typeof step.dy === "number", step.dx || 0, step.dy || 0,
    ]).catch(() => null);
    if (geom && !geom.foundSrc) return `drag source not found: ${step.from_ref || step.from_name || step.name || ""}`;
    if (geom && !geom.foundDst) return `drag target not found: ${step.to_ref || step.to_name || ""}`;
    const gx0 = geom ? geom.x0 : (step.x0 ?? 0.3) * 1280;
    const gy0 = geom ? geom.y0 : (step.y0 ?? 0.5) * 800;
    const gx1 = geom ? geom.x1 : (step.x1 ?? 0.7) * 1280;
    const gy1 = geom ? geom.y1 : (step.y1 ?? 0.5) * 800;
    const gvw = Math.max((geom && geom.vw) || 1280, 1);
    const gvh = Math.max((geom && geom.vh) || 800, 1);
    // Avoid burning ~200ms per stroke on cursor glide animations during multi-stroke canvas batches.
    const fastDragBatch = !!(batchState && batchState.totalDrags >= 2);
    if (!fastDragBatch) {
      const a0 = await runSafe(tabId, pageCursor, ["", gx0 / gvw, gy0 / gvh, msg.tint || "", msg.who || "", false, "grab", "", "", 0, prevCur]);
      const a1 = await runSafe(tabId, pageCursor, ["", gx1 / gvw, gy1 / gvh, msg.tint || "", msg.who || "", false, "grab", "", "", 0, a0 || prevCur]);
      if (a1 && typeof a1.x === "number") {
        tabCursors.set(tabId, { x: a1.x, y: a1.y, nx: a1.x / gvw, ny: a1.y / gvh, mode: "arrow", tint: msg.tint || "", who: msg.who || "" });
      }
    } else {
      tabCursors.set(tabId, { x: gx1, y: gy1, nx: gx1 / gvw, ny: gy1 / gvh, mode: "arrow", tint: msg.tint || "", who: msg.who || "" });
    }
    // Auto-learned per-origin canvas/surface capability cache (Layer 1 + Layer 3):
    // Detects interactive HTML5/WebGL <canvas> targets (>=300x200) and automatically upgrades
    // drags to trusted CDP pointer sequences with a safe >=160ms duration so Excalidraw,
    // tldraw, Figma, Miro, and any unseen canvas app work on Try #1 (unless trusted:false).
    const tabOrigin = (() => { try { return new URL(tab.url || '').origin; } catch { return ''; } })();
    const canvasHit = await runSafe(tabId, (x, y) => {
      const el = document.elementFromPoint(x, y);
      if (!el) return false;
      const cv = el.tagName === 'CANVAS' ? el : (el.closest && el.closest('canvas')) || null;
      if (cv) {
        const r = cv.getBoundingClientRect();
        return r.width >= 300 && r.height >= 200;
      }
      // Also detect full-viewport canvas overlays (e.g. Excalidraw/tldraw pointer capture div above <canvas>)
      for (const c of document.querySelectorAll('canvas')) {
        const r = c.getBoundingClientRect();
        if (r.width >= 300 && r.height >= 200 && x >= r.left && x <= r.right && y >= r.top && y <= r.bottom) return true;
      }
      return false;
    }, [gx0, gy0]);
    const learnedCanvas = !!(tabOrigin && globalThis.__diriSurfaceProfiles && globalThis.__diriSurfaceProfiles[tabOrigin]?.trustedDrag);
    const useTrustedDrag = trusted || (step.trusted !== false && (!!canvasHit || learnedCanvas));

    if (useTrustedDrag) {
      const [, dmods] = normalizeKeyAndMods("Enter", step.mods || 0);
      const cdpMods = (dmods & 1 ? 8 : 0) | (dmods & 2 ? 2 : 0) | (dmods & 4 ? 1 : 0) | (dmods & 8 ? 4 : 0);
      await attach(tabId);
      await cdp(tabId, "Emulation.setFocusEmulationEnabled", { enabled: true });
      await cdp(tabId, "Input.dispatchMouseEvent", { type: "mouseMoved", x: gx0, y: gy0, modifiers: cdpMods });
      await cdp(tabId, "Input.dispatchMouseEvent", { type: "mousePressed", x: gx0, y: gy0, button: "left", buttons: 1, clickCount: 1, modifiers: cdpMods });
      // Safe canvas minimum drag duration (>=160ms) prevents WebGL/Excalidraw dropped strokes on Try #1!
      const rawDur = Number(step.duration_ms || 0);
      const effDur = canvasHit ? Math.max(rawDur || 180, 160) : (rawDur || 120);
      const steps = canvasHit ? 10 : 8;
      const stepMs = Math.max(8, Math.min(22, Math.floor(effDur / steps)));
      for (let i = 1; i <= steps; i++) {
        const t = i / steps;
        const e = t * t * t * (10 + t * (-15 + 6 * t));
        await cdp(tabId, "Input.dispatchMouseEvent", { type: "mouseMoved", x: gx0 + (gx1 - gx0) * e, y: gy0 + (gy1 - gy0) * e, buttons: 1, modifiers: cdpMods });
        await pause(tabId, "input", stepMs);
      }
      await cdp(tabId, "Input.dispatchMouseEvent", { type: "mouseReleased", x: gx1, y: gy1, button: "left", clickCount: 1, modifiers: cdpMods });
      await pause(tabId, "input", 25);
      if (tabOrigin && canvasHit) {
        globalThis.__diriSurfaceProfiles = globalThis.__diriSurfaceProfiles || {};
        globalThis.__diriSurfaceProfiles[tabOrigin] = Object.assign(globalThis.__diriSurfaceProfiles[tabOrigin] || {}, { trustedDrag: true, minDragMs: 160 });
      }
      return "";
    }
    const [, dmods] = normalizeKeyAndMods("Enter", step.mods || 0);
    await run(tabId, pageSyntheticDrag, [gx0, gy0, gx1, gy1, fSel, tSel, dmods, step.duration_ms || 90, !!(geom && geom.draggable)], "ISOLATED", 8000);
    return "";
  }
  // Always deliver real CDP mouseMoved on `hover` (even when `trusted` is false) so CSS `:hover`
  // / Tailwind `group-hover:*` action bars reveal reliably, PLUS dispatch JS pointer/mouse enter events.
  if (step.op === "hover" && frameId === 0 && at && typeof at.x === "number") {
    await attach(tabId);
    await cdp(tabId, "Emulation.setFocusEmulationEnabled", { enabled: true });
    await cdp(tabId, "Input.dispatchMouseEvent", { type: "mouseMoved", x: at.x, y: at.y });
    tabHover.set(tabId, { x: at.x, y: at.y, ts: Date.now() });
    await run(tabId, (x, y, s) => {
      const t = (s && document.querySelector(s)) || document.elementFromPoint(x, y) || document.body;
      const pt = { bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, view: window };
      for (const [ev, Ctor] of [['pointerover', PointerEvent], ['mouseover', MouseEvent], ['pointerenter', PointerEvent], ['mouseenter', MouseEvent], ['pointermove', PointerEvent], ['mousemove', MouseEvent]]) {
        try { t.dispatchEvent(new Ctor(ev, pt)); } catch {}
      }
    }, [at.x, at.y, sel || (at && at.sel) || ""]).catch(() => {});
    await pause(tabId, "input", 30);
    return "";
  }
  const isSheetsUrl = (tab.url || "").includes("docs.google.com/spreadsheets");
  const isCanvasAppUrl = /figma\.com|excalidraw\.com|tldraw\.com|miro\.com/i.test(tab.url || "");
  const isClipKey = isKey && frameId === 0 && (() => {
    const [kn, km] = normalizeKeyAndMods(step.key || "", step.mods || 0);
    const l = kn.toLowerCase();
    return (l === "c" || l === "x" || l === "v") && ((km & 8) || (km & 2)) && !(km & 4);
  })();
  // Auto-use real CDP input for:
  // - clipboard keys (Cmd+C/X/V),
  // - Lexical/Slate/ProseMirror select_text replacements (they ignore untrusted execCommand),
  // - Google Sheets fills/types/keys (Name Box click-focus, cell Input.insertText, Tab/Enter/Escape),
  // - Interactive WebGL/Canvas apps (Figma, Excalidraw, tldraw, Miro) on double-click / key / type
  //   unless caller explicitly set `trusted: false`,
  // - Wide <li role="checkbox"> (Lexical/Notion ::before toggle square).
  const autoTrusted = frameId === 0 && step.trusted !== false && (
    isClipKey ||
    (isFill && (!!step.select_text || isSheetsUrl || isCanvasAppUrl)) ||
    (isKey && (isSheetsUrl || isCanvasAppUrl)) ||
    (step.op === "click" && (!!(at && (at.leftCheckbox || at.needsTrustedClick)) || (isCanvasAppUrl && !!step.double)))
  );
  if ((trusted || autoTrusted) && frameId === 0 && (step.op === "click" || isFill || isKey || step.op === "hover" || step.op === "drag")) {
    await attach(tabId);
    await cdp(tabId, "Emulation.setFocusEmulationEnabled", { enabled: true });
    if (step.op === "click") {
      await cdpClick(tabId, at.x, at.y, step);
    } else if (step.op === "hover") {
      await cdp(tabId, "Input.dispatchMouseEvent", { type: "mouseMoved", x: at.x, y: at.y });
    } else if (step.op === "drag") {
      const m = await cdp(tabId, "Page.getLayoutMetrics");
      const vw = (m && m.cssVisualViewport && m.cssVisualViewport.clientWidth) || 1280;
      const vh = (m && m.cssVisualViewport && m.cssVisualViewport.clientHeight) || 800;
      const x0 = (step.x0 ?? 0.3) * vw, y0 = (step.y0 ?? 0.5) * vh;
      const x1 = (step.x1 ?? 0.7) * vw, y1 = (step.y1 ?? 0.5) * vh;
      await cdp(tabId, "Input.dispatchMouseEvent", { type: "mouseMoved", x: x0, y: y0 });
      await cdp(tabId, "Input.dispatchMouseEvent", { type: "mousePressed", x: x0, y: y0, button: "left", clickCount: 1 });
      for (let i = 1; i <= 8; i++) {
        const t = i / 8;
        const e = t * t * t * (10 + t * (-15 + 6 * t));
        await cdp(tabId, "Input.dispatchMouseEvent", { type: "mouseMoved", x: x0 + (x1 - x0) * e, y: y0 + (y1 - y0) * e, buttons: 1 });
      }
      await cdp(tabId, "Input.dispatchMouseEvent", { type: "mouseReleased", x: x1, y: y1, button: "left", clickCount: 1 });
    } else if (isFill) {
      const mRaw = String(step.mode || "").trim().toLowerCase();
      const mode = (mRaw === "replace" || mRaw === "overwrite") ? "replace"
        : (mRaw === "insert" || mRaw === "caret" || mRaw === "cursor") ? "insert"
        : (mRaw === "start" || mRaw === "prepend" || mRaw === "beginning") ? "start"
        : (mRaw === "end" || mRaw === "append") ? "end"
        : (step.op === "type" ? "insert" : "replace");
      const prep = await run(tabId, (s, md, txt, selTxt, wantNth) => {
        const findDeep = (root, q, d, w) => {
          if (!root || !q) return null;
          const hit = root.querySelector && root.querySelector(q);
          if (hit) return { el: hit, doc: d, win: w };
          for (const el of root.querySelectorAll('*')) {
            if (el.shadowRoot) { const r = findDeep(el.shadowRoot, q, d, w); if (r) return r; }
            if (el.tagName === 'IFRAME') { try { if (el.contentDocument) { const r = findDeep(el.contentDocument, q, el.contentDocument, el.contentWindow || w); if (r) return r; } } catch {} }
          }
          return null;
        };
        const found = s ? findDeep(document, s, document, window) : { el: document.activeElement, doc: document, win: window };
        const e = found && found.el;
        const d = (found && found.doc) || document;
        const w = (found && found.win) || window;
        if (!e) return { err: s ? "missing" : "nothing is focused" };
        if (selTxt) {
          e.focus({ preventScroll: true });
          if (e.tagName === "INPUT" || e.tagName === "TEXTAREA") {
            const v = String(e.value || "");
            let pos = -1, from = 0;
            for (let k = 0; k <= (wantNth || 0); k++) { pos = v.indexOf(selTxt, from); if (pos < 0) return { err: `select_text ${JSON.stringify(selTxt)} not found` }; from = pos + selTxt.length; }
            try { e.setSelectionRange(pos, pos + selTxt.length); } catch {}
            return { selectedText: true };
          }
          if (e.isContentEditable) {
            const tw = d.createTreeWalker(e, NodeFilter.SHOW_TEXT);
            const segs = []; let full = "", nd;
            while ((nd = tw.nextNode())) { const st = nd.data || ""; if (!st.length) continue; segs.push({ node: nd, start: full.length, end: full.length + st.length }); full += st; }
            let pos = -1, from = 0;
            for (let k = 0; k <= (wantNth || 0); k++) { pos = full.indexOf(selTxt, from); if (pos < 0) return { err: `select_text ${JSON.stringify(selTxt)} not found` }; from = pos + selTxt.length; }
            const endPos = pos + selTxt.length;
            let sn = null, so = 0, en = null, eo = 0;
            for (const sg of segs) {
              if (!sn && pos >= sg.start && pos < sg.end) { sn = sg.node; so = pos - sg.start; }
              if (endPos > sg.start && endPos <= sg.end) { en = sg.node; eo = endPos - sg.start; break; }
            }
            const sl = w.getSelection();
            if (!sn || !en || !sl) return { err: `select_text ${JSON.stringify(selTxt)} not found` };
            const r = d.createRange(); r.setStart(sn, so); r.setEnd(en, eo); sl.removeAllRanges(); sl.addRange(r);
            return { selectedText: true };
          }
        }
        if (e.tagName === "SELECT") {
          e.focus({ preventScroll: true });
          const o = [...e.options].find((o) => o.value === txt || o.text.trim() === txt);
          if (!o) return { err: "no-option" };
          e.value = o.value;
          e.dispatchEvent(new Event("input", { bubbles: true }));
          e.dispatchEvent(new Event("change", { bubbles: true }));
          return { select: true };
        }
        const PRESERVED_SEL = '.gmail_signature_prefix,.gmail_signature,[data-smartmail="gmail_signature"],.gmail_quote,.gmail_extra,.gmail_attr,blockquote.gmail_quote,blockquote[type="cite"],#AppleMailSignature,#Signature,#divRplyFwdMsg,.protonmail_signature_block,.protonmail_quote,[data-signature],[data-testid*="signature" i],[class*="email-signature" i],[class*="mail-signature" i]';
        const isSigSep = (n) => {
          if (!n) return false;
          if (n.nodeType === 3) { const s = (n.data || '').replace(/\u00a0/g, ' ').trim(); return s === '' || s === '--'; }
          if (n.nodeType === 1) {
            if (n.tagName === 'BR') return n.getAttribute('clear') === 'all';
            if (n.matches && n.matches('.gmail_signature_prefix')) return true;
            const s = (n.textContent || '').replace(/\u00a0/g, ' ').trim();
            if (s === '--' && !n.querySelector('img,a,input,textarea')) return true;
          }
          return false;
        };
        const findBoundary = (el) => {
          if (!el || !el.querySelector) return null;
          const hit = el.querySelector(PRESERVED_SEL);
          if (!hit || hit === el) return null;
          let b = hit;
          while (b.parentNode && b.parentNode !== el) {
            let hasBefore = false;
            for (let p = b.previousSibling; p; p = p.previousSibling) {
              if (!isSigSep(p) && !(p.nodeType === 1 && p.tagName === 'BR')) { hasBefore = true; break; }
            }
            if (hasBefore) break;
            b = b.parentNode;
          }
          while (b.previousSibling && isSigSep(b.previousSibling)) b = b.previousSibling;
          return b;
        };
        const isBefore = (node, boundary) => {
          if (!node || !boundary) return true;
          if (node === boundary || (boundary.contains && boundary.contains(node))) return false;
          return !!(node.compareDocumentPosition(boundary) & 4);
        };
        if (e.isContentEditable) {
          const inside = d.activeElement === e || (d.activeElement && e.contains(d.activeElement));
          if (!inside) e.focus({ preventScroll: true });
          const sl = w.getSelection();
          const boundary = findBoundary(e);
          if (boundary && sl) {
            if (md === "replace") {
              const del = d.createRange();
              del.setStart(e, 0);
              del.setEndBefore(boundary);
              del.deleteContents();
              const slot = d.createElement("div");
              slot.appendChild(d.createElement("br"));
              boundary.parentNode.insertBefore(slot, boundary);
              if (!(boundary.nodeType === 1 && boundary.tagName === "BR")) {
                const gap = d.createElement("div");
                gap.setAttribute("data-diri-sig-gap", "1");
                gap.appendChild(d.createElement("br"));
                boundary.parentNode.insertBefore(gap, boundary);
              }
              const r = d.createRange();
              r.setStart(slot, 0);
              r.collapse(true);
              sl.removeAllRanges();
              sl.addRange(r);
              return { preserved: true };
            }
            if (md === "insert" && sl.rangeCount > 0 && sl.anchorNode && e.contains(sl.anchorNode) && isBefore(sl.anchorNode, boundary)) {
              return { preserved: true };
            }
            if (md === "start") {
              const r = d.createRange();
              if (e.firstChild && e.firstChild !== boundary && isBefore(e.firstChild, boundary)) {
                r.setStart(e.firstChild, 0);
              } else {
                const slot = d.createElement("div");
                slot.appendChild(d.createElement("br"));
                e.insertBefore(slot, e.firstChild || boundary);
                r.setStart(slot, 0);
              }
              r.collapse(true);
              sl.removeAllRanges();
              sl.addRange(r);
              return { preserved: true };
            }
            let anchor = boundary.previousSibling;
            while (anchor && anchor.nodeType === 1 && anchor.getAttribute && anchor.getAttribute("data-diri-sig-gap") === "1") {
              anchor = anchor.previousSibling;
            }
            const r = d.createRange();
            if (anchor && isBefore(anchor, boundary)) {
              if (anchor.nodeType === 3) r.setStart(anchor, anchor.data.length);
              else { r.selectNodeContents(anchor); r.collapse(false); }
            } else {
              const slot = d.createElement("div");
              slot.appendChild(d.createElement("br"));
              boundary.parentNode.insertBefore(slot, boundary);
              r.setStart(slot, 0);
            }
            r.collapse(true);
            sl.removeAllRanges();
            sl.addRange(r);
            return { preserved: true };
          }
        }
        const isSheetsCell = (location.host || "").includes("docs.google.com") && (location.pathname || "").includes("/spreadsheets") && e.id !== "t-name-box" && e.id !== "t-formula-bar-input" && !(e.closest && e.closest("#t-formula-bar-input-container"));
        if (isSheetsCell) {
          // Google Sheets distinguishes selection mode (Zoom list enabled) from edit mode (Zoom list disabled).
          // Never call execCommand('selectAll') on a non-editing cell (selects entire sheet!).
          const zoom = d.querySelector('[aria-label*="Zoom list"]');
          const inEditMode = !!(zoom && zoom.getAttribute("aria-disabled") === "true");
          if (inEditMode && md === "replace" && e.isContentEditable && (e.textContent || "").length > 0 && w.getSelection) {
            const r = d.createRange();
            r.selectNodeContents(e);
            const sl = w.getSelection();
            sl.removeAllRanges();
            sl.addRange(r);
          }
          return { isSheetsCell: true, inEditMode };
        }
        if (md === "replace") {
          e.focus({ preventScroll: true });
          if (e.select) e.select();
          else d.execCommand("selectAll");
          return { isNameBox: e.id === "t-name-box" };
        }
        if (e.tagName === "INPUT" || e.tagName === "TEXTAREA") {
          if (d.activeElement !== e) e.focus({ preventScroll: true });
          const n = e.value.length;
          if (md === "start") { try { e.setSelectionRange(0, 0); } catch {} }
          else if (md === "end") { try { e.setSelectionRange(n, n); } catch {} }
        } else if (e.isContentEditable) {
          const inside = d.activeElement === e || (d.activeElement && e.contains(d.activeElement));
          if (!inside) e.focus({ preventScroll: true });
          const sl = w.getSelection();
          if (sl && !(md === "insert" && sl.rangeCount > 0 && sl.anchorNode && e.contains(sl.anchorNode))) {
            const r = d.createRange();
            const tw = d.createTreeWalker(e, NodeFilter.SHOW_TEXT);
            let firstTxt = null, lastTxt = null, nd;
            while ((nd = tw.nextNode())) { if ((nd.data || "").length) { if (!firstTxt) firstTxt = nd; lastTxt = nd; } }
            if (md === "start" && firstTxt) { r.setStart(firstTxt, 0); r.collapse(true); }
            else if (md === "end" && lastTxt) { r.setStart(lastTxt, lastTxt.data.length); r.collapse(true); }
            else { r.selectNodeContents(e); r.collapse(md === "start"); }
            sl.removeAllRanges();
            sl.addRange(r);
          }
        }
        return {
          isNameBox: e.id === "t-name-box",
          isChat: !!((e.getAttribute && (e.getAttribute("enterkeyhint") === "send" || /\b(message|chat|reply|prompt|comment|channel|dm|thread|slack|discord|composer)\b/i.test((e.getAttribute("aria-label") || "") + " " + (e.getAttribute("placeholder") || "") + " " + (e.getAttribute("data-qa") || "") + " " + (e.id || "") + " " + (e.className || "")) && !/message body/i.test(e.getAttribute("aria-label") || "")))),
        };
      }, [sel || (at && at.sel) || "", mode, step.text || "", step.select_text || "", step.nth || 0]);
      if (prep && prep.err === "missing") return `@${String(step.ref).replace(/^@/, "")} is not on the page any more; read the page again`;
      if (prep && prep.err === "no-option") return `no option "${step.text}"`;
      if (prep && prep.err) return prep.err;
      // On Google Sheets Name Box, click it via CDP first so Sheets exits any open cell editor cleanly!
      if (prep && prep.isNameBox && at && typeof at.x === "number") {
        await cdpClick(tabId, at.x, at.y, {});
        await pause(tabId, "input", 25);
        await cdpKey(tabId, "a", 8);
      }
      // On Google Sheets cells in selection mode, Input.insertText alone is dropped until Enter/F2 opens edit mode!
      if (prep && prep.isSheetsCell && !prep.inEditMode && step.text) {
        if (mode === "replace") {
          await cdpKey(tabId, "Backspace", 0);
          await pause(tabId, "input", 15);
        }
        await cdpKey(tabId, "Enter", 0);
        await pause(tabId, "input", 25);
      }
      if (!prep || !prep.select) {
        if (step.text) {
          const txt = String(step.text);
          if (txt.includes("\n") && ((prep && prep.isChat) || step.submit)) {
            // Enter-to-send chat composer (Slack, Discord, ChatGPT, Claude, Linear comments):
            // split on \n and send Shift+Enter between lines so bare Enter never sends half a message!
            const lines = txt.split("\n");
            for (let li = 0; li < lines.length; li++) {
              if (lines[li]) await cdp(tabId, "Input.insertText", { text: lines[li] });
              if (li + 1 < lines.length) await cdpKey(tabId, "Enter", 1);
            }
          } else {
            await cdp(tabId, "Input.insertText", { text: txt });
          }
        }
        else if (mode === "replace" && !(prep && (prep.preserved || prep.selectedText || prep.isSheetsCell))) await cdpKey(tabId, "Backspace", 0);
      }
      if (step.submit) {
        await cdpKey(tabId, "Enter", 0);
        if (isSheetsUrl || (prep && prep.isNameBox) || /name box/i.test(step.name || "")) await pause(tabId, "input", 70);
      }
    } else if (isKey) {
      const [kname, kmods] = normalizeKeyAndMods(step.key || "Enter", step.mods || 0);
      const isPaste = kname.toLowerCase() === "v" && ((kmods & 8) || (kmods & 2)) && !(kmods & 4);
      const isCopy = (kname.toLowerCase() === "c" || kname.toLowerCase() === "x") && ((kmods & 8) || (kmods & 2)) && !(kmods & 5);
      const effClip = (batchState && batchState.copied) ? batchState.copied : (step.clipboard || "");
      const effHtml = (batchState && batchState.copied) ? "" : (step.clipboard_html || "");
      const isSheets = (tab.url || "").includes("docs.google.com/spreadsheets");
      if (isPaste && isSheets && !(batchState && batchState.copied)) {
        // Google Sheets manages its own internal copy/paste buffer; deliver real CDP Cmd+V with focus emulation!
        await cdpKey(tabId, kname, kmods);
        await pause(tabId, "input", 50);
      } else if (isPaste && (effClip || effHtml)) {
        const plainOnly = !!(kmods & 1);
        const res = await run(tabId, (clipText, clipHtml, plain) => {
          let d = document;
          let t = d.activeElement || d.body;
          while (t && t.tagName === "IFRAME") {
            try { if (t.contentDocument && t.contentDocument.activeElement) { d = t.contentDocument; t = d.activeElement; continue; } } catch {}
            break;
          }
          const html = plain ? "" : (clipHtml || "");
          let prevented = false;
          try {
            const dt = new DataTransfer();
            if (clipText) dt.setData("text/plain", clipText);
            if (html) dt.setData("text/html", html);
            prevented = !t.dispatchEvent(new ClipboardEvent("paste", { bubbles: true, cancelable: true, composed: true, clipboardData: dt }));
          } catch {}
          if (prevented) return { done: true };
          if (t && t.isContentEditable && html && d.execCommand("insertHTML", false, html)) {
            return { done: true };
          }
          return { done: false };
        }, [effClip, effHtml, plainOnly]);
        if ((!res || !res.done) && effClip) {
          if (isSheets) await cdpKey(tabId, kname, kmods);
          else await cdp(tabId, "Input.insertText", { text: effClip });
        }
      } else if (isCopy) {
        // Capture TSV / text from canvas spreadsheets (Google Sheets, Airtable, AG-Grid) and text selections!
        const evName = kname.toLowerCase() === "x" ? "cut" : "copy";
        const cap = await run(tabId, (evType) => {
          let d = document;
          let t = d.activeElement || d.body;
          while (t && t.tagName === "IFRAME") {
            try { if (t.contentDocument && t.contentDocument.activeElement) { d = t.contentDocument; t = d.activeElement; continue; } } catch {}
            break;
          }
          let txt = "";
          if (t && (t.tagName === "INPUT" || t.tagName === "TEXTAREA")) {
            const s = t.selectionStart ?? 0, en = t.selectionEnd ?? 0;
            if (en > s) txt = t.value.slice(s, en);
          } else {
            const w = d.defaultView || window;
            const sl = w.getSelection && w.getSelection();
            if (sl) txt = sl.toString();
          }
          try {
            const dt = new DataTransfer();
            if (txt) dt.setData("text/plain", txt);
            t.dispatchEvent(new ClipboardEvent(evType, { bubbles: true, cancelable: true, composed: true, clipboardData: dt }));
            const fromDt = dt.getData("text/plain");
            if (fromDt) txt = fromDt;
          } catch {}
          return { copied: txt };
        }, [evName]).catch(() => null);
        if (cap && cap.copied && batchState) batchState.copied = cap.copied;
        if (isSheets || !cap || !cap.copied) await cdpKey(tabId, kname, kmods);
      } else {
        await cdpKey(tabId, kname, kmods);
        if (isSheetsUrl) await pause(tabId, "input", 45);
      }
    }
    return "";
  }
  let r;
  try {
    const s = Object.assign({}, step);
    if (isKey && batchState && batchState.copied && !s.clipboard_override) {
      const low = String(s.key || "").toLowerCase();
      if (low === "v" && (((s.mods || 0) & 8) || ((s.mods || 0) & 2))) {
        s.clipboard = batchState.copied;
        s.clipboard_html = "";
      }
    }
    if (step.op === "click" && !sel && !hasSem && at) {
      s.x = at.x;
      s.y = at.y;
    }
    // trusted:false is the agent saying it wants the plain click and nothing after it.
    const follow = step.op === "click" && frameId === 0 && !step.right && !step.double && step.trusted !== false;
    let before = null;
    if (follow) {
      s.probe = true;
      let page = await run(tabId, pageStarted, [], "MAIN", 1000).catch(() => null);
      if (!page) { // the person's tab, opened before the agent could watch it
        await chrome.scripting.executeScript({ target: { tabId }, files: ["timers.js"], world: "MAIN" }).catch(() => {});
        page = await run(tabId, pageStarted, [], "MAIN", 1000).catch(() => null);
      }
      before = { x: s.x, y: s.y, spawned: (spawnedBy.get(tabId) || []).length, page };
    }
    r = await run(tabId, pageStep, [s, sel], "ISOLATED", 6000, frameId);
    if (r && r.probe) {
      const note = await followClick(tabId, r.probe, before, step);
      if (note && batchState) batchState.notes.push(note);
      return "";
    }
    if (isFill && step.submit && ((tab.url || "").includes("docs.google.com/spreadsheets") || /name box/i.test(step.name || ""))) {
      await pause(tabId, "input", 65);
    }
  } catch (e) {
    if (e && e.code === "script_timeout") {
      // Check if a JS alert/confirm/prompt dialog is blocking the tab.
      try {
        await attach(tabId);
        await pageEvents(tabId);
      } catch {}
      if (batchState) batchState.stuck = true;
      const dlg = pendingDialogs.get(tabId);
      if (dlg) {
        if (batchState) batchState.dialog = dlg;
        return `dialog (${dlg.type}): ${JSON.stringify(dlg.message)} — handle with {"op":"dialog","accept":true}`;
      }
      return e.message;
    }
    return ""; // the step started a navigation; settle() waits for it
  }
  if (r && r.copied && batchState) batchState.copied = r.copied;
  if (r && r.customSelectPending) {
    const want = r.customSelectPending;
    const st0 = performance.now();
    while (performance.now() - st0 < 900) {
      await pause(tabId, "load", 30);
      const pick = await runSafe(tabId, (w) => {
        const clean = (s) => (s || '').replace(/\s+/g, ' ').trim().toLowerCase();
        const shown = (el) => {
          if (!el) return false;
          if (el.checkVisibility) { try { return el.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true }); } catch {} }
          const rc = el.getBoundingClientRect();
          return rc.width > 0 && rc.height > 0;
        };
        const opts = [...document.querySelectorAll('[role=option],[role=menuitem],[role=menuitemradio],[role=listbox] li,[role=menu] button')].filter(shown);
        const hit = opts.find((o) => clean(o.innerText || o.getAttribute('aria-label')) === w)
          || opts.find((o) => clean(o.innerText || o.getAttribute('aria-label')).includes(w));
        if (!hit) return false;
        hit.scrollIntoView({ block: 'nearest' });
        hit.click();
        return true;
      }, [want]);
      if (pick) return "";
    }
    return `no option "${step.text}"`;
  }
  if (r && r.err === "missing") {
    return sel
      ? `@${String(step.ref).replace(/^@/, "")} is not on the page any more; read the page again`
      : `no element matches role=${JSON.stringify(step.role || "")} name=${JSON.stringify(step.name || "")}`;
  }
  if (r && r.err === "no-option") return `no option "${step.text}"`;
  if (r && r.err) return r.err;
  return "";
}

// The page's pixels through the debugger, or null when another extension's frame is in the way
// and may not be moved.
function debuggerShot(tabId, mayLift, opts = null) {
  return timed(tabId, "shot", () => debuggerShotRaw(tabId, mayLift, opts));
}

async function debuggerShotRaw(tabId, mayLift, opts) {
  try {
    await attach(tabId, mayLift);
    const m = await cdp(tabId, "Page.getLayoutMetrics", {}, mayLift);
    const vp = m.cssVisualViewport || {};
    const vw = Math.max(1, vp.clientWidth || 1280);
    const vh = Math.max(1, vp.clientHeight || 720);
    const scrollX = vp.pageX || 0;
    const scrollY = vp.pageY || 0;
    const quality = opts && opts.quality ? opts.quality : 60;
    // Direct CDP clip + scale + quality skips service-worker bitmap decode/re-encode.
    // Only use clip with scale < 1 on background tabs: on an active tab the person is
    // looking at, Chromium redraws the visible page shrunk into its top-left corner (#1266).
    if (opts && opts.directClip) {
      const clipX = scrollX + opts.relX;
      const clipY = scrollY + opts.relY;
      const clipW = opts.hasCustomClip ? opts.clipW : vw;
      const clipH = opts.hasCustomClip ? opts.clipH : vh;
      const scale = Math.min(1, opts.maxDim / Math.max(clipW, 1));
      const clipped = await withTimeout(
        cdp(tabId, "Page.captureScreenshot", {
          format: "jpeg",
          quality,
          clip: { x: clipX, y: clipY, width: clipW, height: clipH, scale },
        }, mayLift).catch((e) => {
          if (!mayLift && OTHER_EXT.test(String(e && e.message))) throw e;
          return null;
        }),
        3000,
        null,
      );
      if (clipped && clipped.data) {
        return { data: clipped.data, vw, vh, clipW, clipH, scale, clipped: true };
      }
    }
    // Capture at the page's own size: a clip with scale < 1 makes Chromium redraw the visible
    // page at that scale, so a tab the person is looking at shrinks into its top-left corner.
    const shot = await withTimeout(
      cdp(tabId, "Page.captureScreenshot", { format: "jpeg", quality: Math.max(quality, 80) }, mayLift),
      3000,
      null,
    );
    if (!shot) throw fail("no_screenshot", "the browser did not draw this background tab; read its text instead");
    return { data: shot.data, vw, vh, clipped: false };
  } catch (e) {
    if (mayLift || !OTHER_EXT.test(String(e && e.message))) throw e;
    return null;
  }
}

// What the window shows, when this tab is the one in front. Null if it is not, or if the person
// switched tabs meanwhile: the picture would then be of a tab the agent may not see.
async function visibleShot(tab) {
  let switched = false;
  const onSwitch = (info) => { if (info.windowId === tab.windowId) switched = true; };
  chrome.tabs.onActivated.addListener(onSwitch);
  try {
    if (!(await chrome.tabs.get(tab.id)).active) return null;
    const dims = await run(tab.id, () => ({ vw: innerWidth, vh: innerHeight }));
    const vw = Math.max(1, (dims && dims.vw) || 1280);
    const vh = Math.max(1, (dims && dims.vh) || 720);
    const take = () => chrome.tabs.captureVisibleTab(tab.windowId, { format: "jpeg", quality: 90 });
    // The browser allows two of these a second.
    const url = await timed(tab.id, "shot", () => take().catch(() => sleep(600).then(take)));
    if (switched || !(await chrome.tabs.get(tab.id)).active) return null;
    return { data: url.slice(url.indexOf(",") + 1), vw, vh, clipped: false };
  } catch {
    return null;
  } finally {
    chrome.tabs.onActivated.removeListener(onSwitch);
  }
}

const OPS = {
  async status() {
    return { version: VERSION };
  },

  async open(msg) {
    const s = await state();
    const windowId = await targetWindow(s, msg.lane);
    let tab;
    if (windowId === null) {
      // No browser window open: an unfocused, minimized one rather than a window in front.
      const w = await chrome.windows.create({ url: msg.url || "about:blank", focused: false, state: "minimized" });
      tab = w.tabs[0];
    } else {
      tab = await chrome.tabs.create({ windowId, url: "about:blank", active: false });
    }
    s.owned[tab.id] = msg.lane;
    await addToGroup(s, msg, tab);
    await save();
    const unwatch = await watchTab(tab.id);
    try {
      if (msg.url && msg.url !== "about:blank") await chrome.tabs.update(tab.id, { url: msg.url });
      await waitLoad(tab.id, 10000);
      await settle(tab.id, 3000, 120);
    } finally {
      await unwatch();
    }
    try {
      const cur = await runSafe(tab.id, pageCursor, ["", 0.5, 0.28, msg.tint || "", msg.who || "", false, "arrow", "", "", 0, null]);
      if (cur && typeof cur.x === "number") {
        tabCursors.set(tab.id, { x: cur.x, y: cur.y, nx: 0.5, ny: 0.28, mode: "arrow", tint: msg.tint || "", who: msg.who || "" });
      }
    } catch {}
    return { tab: tab.id, text: await snapshotOf(tab.id) };
  },

  async snapshot(msg) {
    const tab = await usableTab(msg);
    if (tab.status !== "complete") await waitLoad(tab.id, 5000);
    const cur = tabCursors.get(tab.id);
    if (cur) {
      runSafe(tab.id, pageCursor, ["", cur.nx ?? 0.5, cur.ny ?? 0.28, cur.tint || msg.tint || "", cur.who || msg.who || "", false, cur.mode || "arrow", "", "", 0, cur]).catch(() => {});
    }
    return { tab: tab.id, text: await snapshotOf(tab.id) };
  },

  async scene_nodes(msg) {
    const tab = await usableTab(msg);
    if (tab.status !== "complete") await waitLoad(tab.id, 5000);
    const nodes = await runSafe(tab.id, pageSceneNodes, []);
    return { tab: tab.id, nodes: Array.isArray(nodes) ? nodes : [] };
  },

  async read_ref(msg) {
    const tab = await usableTab(msg);
    if (tab.status !== "complete") await waitLoad(tab.id, 5000);
    const parsed = parseRef(msg.ref);
    if (msg.ref && !parsed.sel) throw fail("bad_ref", `${msg.ref} is not a page ref; use @eN or @f<id>eN from the snapshot`);
    const r = await runSafe(tab.id, pageReadRef, [parsed.sel, msg.role || "", msg.name || "", msg.nth || 0, msg.max_chars || 16000], parsed.frameId);
    if (!r || r.err === "missing") throw fail("missing", `${msg.ref || msg.name || "element"} is not on the page any more; read the page again`);
    return Object.assign({ tab: tab.id }, r);
  },

  async console(msg) {
    const tab = await usableTab(msg);
    const logs = await run(tab.id, () => (window.__diriT && Array.isArray(window.__diriT.logs)) ? window.__diriT.logs.slice(-30) : [], [], "MAIN").catch(() => []);
    return { tab: tab.id, logs: logs || [] };
  },

  async eval(msg) {
    const tab = await usableTab(msg);
    const expr = String(msg.expr || "null");
    const wrapped = `(async () => { const __v = await (async () => { return (${expr}); })(); if (__v === undefined) return "null"; try { return JSON.stringify(__v); } catch { return JSON.stringify(String(__v)); } })()`;
    await attach(tab.id);
    try {
      const res = await cdp(tab.id, "Runtime.evaluate", {
        expression: wrapped,
        returnByValue: true,
        awaitPromise: true,
      });
      if (res && res.exceptionDetails) {
        const d = (res.exceptionDetails.exception && res.exceptionDetails.exception.description) || res.exceptionDetails.text || "JavaScript exception";
        throw fail("eval_error", d);
      }
      const val = res && res.result && typeof res.result.value === "string" ? res.result.value : "null";
      return { tab: tab.id, value: val };
    } finally {
      scheduleDetach(tab.id);
    }
  },

  async set_viewport(msg) {
    const tab = await usableTab(msg);
    const width = Math.max(320, Math.min(3840, Number(msg.width) || 1440));
    const height = Math.max(240, Math.min(2160, Number(msg.height) || 900));
    await attach(tab.id);
    await cdp(tab.id, "Emulation.setDeviceMetricsOverride", {
      width,
      height,
      deviceScaleFactor: 1,
      mobile: false,
    });
    return { tab: tab.id, width, height };
  },

  async act(msg) {
    const tab = await usableTab(msg);
    const s = await state();
    const t0 = performance.now();
    let executed = 0;
    let error = "";
    const stepsArr = Array.isArray(msg.steps) ? msg.steps : [];
    const totalDrags = stepsArr.filter((st) => String(st && (st.op || st.action) || "").toLowerCase() === "drag").length;
    const pureScrollBatch = stepsArr.length > 0 && stepsArr.every((st) => {
      const o = String(st && (st.op || st.action) || "").toLowerCase();
      return o === "scroll" || o === "swipe" || o === "scroll_to" || o === "scroll_to_top" || o === "wait";
    });
    const fpMode = (msg.fast_path === "guard" || msg.fast_path === "shadow") ? msg.fast_path : "";
    const batchState = {
      copied: "", dialog: null, stuck: false, notes: [], totalDrags, mutations: [],
      guard: fpMode ? { mode: fpMode, checks: 0, refused: false, shadow_drifted: false, reason: "none", detail: "", region: "", ref: "" } : null,
    };
    spawnedBy.set(tab.id, []);
    let guardedWin = null;
    try {
      const [actTab] = await chrome.tabs.query({ active: true, windowId: tab.windowId });
      if (actTab && actTab.id !== tab.id && !owns(s, msg.lane, actTab.id)) {
        activeGuard.set(tab.windowId, actTab.id);
        guardedWin = tab.windowId;
      }
    } catch {}
    const unwatch = pureScrollBatch ? (async () => {}) : await watchTab(tab.id);
    let snapText = "";
    try {
      for (let idx = 0; idx < stepsArr.length; ) {
        // Zero-copy in-page batching: coalesce >= 2 consecutive in-page steps (canvas strokes,
        // feed scrolls, keys, coord clicks) into ONE single executeScript round-trip + MutationObserver delta!
        if (msg.via !== "cdp" && !fpMode && isInPageBatchable(stepsArr[idx], tab.url)) {
          let end = idx + 1;
          while (end < stepsArr.length && isInPageBatchable(stepsArr[end], tab.url)) end++;
          if (end - idx >= 2) {
            const sub = stepsArr.slice(idx, end);
            const br = await run(tab.id, pageRunBatch, [sub], "ISOLATED", 15000);
            if (br && Array.isArray(br.mutations) && br.mutations.length) {
              for (const mline of br.mutations) {
                if (batchState.mutations.length < 40) batchState.mutations.push(mline);
              }
            }
            if (br && br.lastCursor && typeof br.lastCursor.x === "number") {
              const lc = br.lastCursor;
              tabCursors.set(tab.id, { x: lc.x, y: lc.y, nx: lc.x / Math.max(lc.vw || 1280, 1), ny: lc.y / Math.max(lc.vh || 800, 1), mode: "arrow", tint: msg.tint || "", who: msg.who || "" });
            }
            executed += (br && typeof br.executed === "number") ? br.executed : 0;
            if (br && br.error) {
              error = br.error;
              break;
            }
            idx = end;
            continue;
          }
        }
        const step = stepsArr[idx];
        const trusted = msg.via === "cdp" || !!step.trusted;
        error = await doStep(tab, msg, step, trusted, batchState);
        if (error) {
          if (step && step.optional) { error = ""; idx++; continue; }
          break;
        }
        executed++;
        if (idx < stepsArr.length - 1 && (step.op === "click" || (step.op === "key" && /^(enter|return)$/i.test(step.key || "")) || step.submit)) {
          await settle(tab.id, 1500, msg.fast_batch ? 12 : 20);
        }
        idx++;
      }
      const fastGuardOk = fpMode === "guard" && !error && !(batchState.guard && batchState.guard.refused);
      if (!batchState.dialog) {
        if (batchState.stuck) {
          // The page has just not answered for 6 s; the read below is its one more chance.
        } else if (pureScrollBatch || fastGuardOk) {
          await sleep(15);
        } else {
          await settle(tab.id, msg.fast_batch ? 2000 : 5000, msg.fast_batch ? 12 : 25);
        }
      }
      // Capture snapshot BEFORE detaching CDP so CSS `:hover`-revealed toolbars (e.g. Slack/Discord
      // message actions) stay visible in the returned snapshot!
      if (!batchState.dialog && !msg.skip_snapshot && !(msg.fast_batch && !error) && !fastGuardOk) {
        try { snapText = await snapshotOf(tab.id, batchState.stuck); } catch {}
      }
    } finally {
      await unwatch();
      await putFramesBack(tab.id);
      if (!batchState.dialog) scheduleDetach(tab.id);
      if (guardedWin !== null) activeGuard.delete(guardedWin);
    }
    const spawnedIds = spawnedBy.get(tab.id) || [];
    spawnedBy.delete(tab.id);
    const opened_tabs = [];
    for (const nid of spawnedIds) {
      try {
        const nt = await chrome.tabs.get(nid);
        opened_tabs.push({ tab: nt.id, title: nt.title || "", url: nt.url || "" });
      } catch {}
    }
    const out = { tab: tab.id, executed, error, ms: Math.round(performance.now() - t0), text: snapText };
    if (batchState.copied) out.copied = batchState.copied;
    if (batchState.dialog) out.dialog = batchState.dialog;
    if (batchState.notes.length) out.notes = batchState.notes;
    if (batchState.mutations.length) out.mutations = batchState.mutations;
    if (batchState.guard) {
      out.guard = batchState.guard;
      if (batchState.guard.refused) out.target_changed = true;
    }
    if (opened_tabs.length) out.opened_tabs = opened_tabs;
    return out;
  },

  async screenshot(msg) {
    const tab = await usableTab(msg);
    const annotate = !!msg.annotate;
    const sc = msg.screenshot_clip && typeof msg.screenshot_clip === "object" ? msg.screenshot_clip : null;
    const hasCustomClip = !!(sc && Number(sc.width) > 0 && Number(sc.height) > 0);
    const relX = hasCustomClip ? Math.max(0, Number(sc.x) || 0) : 0;
    const relY = hasCustomClip ? Math.max(0, Number(sc.y) || 0) : 0;
    const reqClipW = hasCustomClip ? Math.max(1, Number(sc.width)) : 0;
    const reqClipH = hasCustomClip ? Math.max(1, Number(sc.height)) : 0;
    const maxDim = Math.max(64, Math.min(4096, Number(msg.max_image_dimension) || 800));
    const quality = Math.max(10, Math.min(100, Number(msg.screenshot_quality) || 60));
    const shotOpts = {
      directClip: !tab.active,
      hasCustomClip,
      relX,
      relY,
      clipW: reqClipW,
      clipH: reqClipH,
      maxDim,
      quality,
    };
    try {
      const marks = annotate ? ((await run(tab.id, pageMarks).catch(() => null)) || {}).marks || [] : null;
      // Next to another extension's frame (a password manager's menu) the debugger is refused.
      // The browser's own capture does not mind, but only sees the tab in front; for any other
      // tab that frame leaves the page while the picture is taken. The live view (passive) runs
      // after every step and skips that.
      let shot = await debuggerShot(tab.id, false, shotOpts) || await visibleShot(tab);
      if (!shot && !msg.passive) shot = await debuggerShot(tab.id, true, shotOpts);
      if (!shot) throw fail("no_screenshot", "another extension has a menu open in this tab, so it cannot be captured; read its text instead");

      const clipW = hasCustomClip ? reqClipW : shot.vw;
      const clipH = hasCustomClip ? reqClipH : shot.vh;
      const adjMarks = hasCustomClip && marks
        ? marks.map((mk) => ({ id: mk.id, x: mk.x - relX, y: mk.y - relY, w: mk.w, h: mk.h }))
        : marks;

      if (shot.clipped) {
        if (annotate && adjMarks && adjMarks.length) {
          const img = await shrinkShot(shot.data, 1, clipW, adjMarks, quality / 100);
          return { tab: tab.id, data: img.data, w: img.w, h: img.h, css_w: clipW, css_h: Math.round(clipW * img.h / Math.max(img.w, 1)), annotated: true };
        }
        const sz = jpegSize(shot.data);
        const w = sz ? sz.w : Math.max(1, Math.round(clipW * shot.scale));
        const h = sz ? sz.h : Math.max(1, Math.round(clipH * shot.scale));
        return { tab: tab.id, data: shot.data, w, h, css_w: clipW, css_h: Math.round(clipW * h / Math.max(w, 1)), annotated: annotate };
      }

      const scale = Math.min(1, maxDim / Math.max(clipW, 1));
      const crop = hasCustomClip ? { x: relX, y: relY, w: clipW, h: clipH, vw: shot.vw, vh: shot.vh } : null;
      const img = await shrinkShot(shot.data, scale, clipW, adjMarks, quality / 100, crop);
      // w and h are the image's own pixels (twice the page's on a retina screen); css_w and css_h
      // are the part of the page it shows, so a point in one can be found in the other.
      return { tab: tab.id, data: img.data, w: img.w, h: img.h, css_w: clipW, css_h: Math.round(clipW * img.h / Math.max(img.w, 1)), annotated: annotate };
    } finally {
      await putFramesBack(tab.id);
      scheduleDetach(tab.id);
    }
  },

  // Continuous compositor-driven screencast for smooth `cua_record` video capture (during live
  // cursor glides, typing, and UI transitions with zero infobar flicker). Chrome does not draw a
  // background tab, so without focus emulation the screencast gets no frames at all; it lasts
  // until the debugger detaches.
  async screencast_start(msg) {
    const tab = await usableTab(msg);
    await attach(tab.id);
    await cdp(tab.id, "Emulation.setFocusEmulationEnabled", { enabled: true });
    const fps = Math.max(4, Math.min(20, Number(msg.fps) || 12));
    const maxWidth = Math.max(320, Math.min(1920, Number(msg.width) || 1280));
    const maxHeight = Math.max(240, Math.min(1200, Number(msg.height) || 720));
    screencasts.set(tab.id, {
      frames: [],
      lastTs: 0,
      minGapMs: Math.max(50, Math.round(1000 / fps)),
      maxFrames: 240,
    });
    await cdp(tab.id, "Page.startScreencast", {
      format: "jpeg",
      quality: 65,
      maxWidth,
      maxHeight,
      everyNthFrame: 1,
    });
    return { tab: tab.id, ok: true };
  },

  async screencast_drain(msg) {
    const tab = await usableTab(msg);
    const sc = screencasts.get(tab.id);
    const limit = Math.max(1, Math.min(24, Number(msg.max_frames) || 12));
    const frames = sc ? sc.frames.splice(0, limit) : [];
    const more = !!(sc && sc.frames.length > 0);
    // on=false: the debugger detached (the person cancelled it, a lease ended) and took the
    // screencast with it; the recorder starts it again.
    return { tab: tab.id, frames, more, on: !!sc };
  },

  async screencast_stop(msg) {
    const tab = await usableTab(msg);
    const sc = screencasts.get(tab.id);
    const limit = Math.max(1, Math.min(24, Number(msg.max_frames) || 12));
    const frames = sc ? sc.frames.splice(0, limit) : [];
    const more = !!(sc && sc.frames.length > 0);
    if (!more) {
      screencasts.delete(tab.id);
      await cdp(tab.id, "Page.stopScreencast").catch(() => {});
      scheduleDetach(tab.id);
    }
    return { tab: tab.id, frames, more };
  },

  // Background-tab-safe scoped MutationObserver watches (`cua_watch`). Zero tab switching, zero focus steal.
  async watch_create(msg) {
    const tab = await usableTab(msg);
    const cfg = msg.watch || {};
    const payload = await run(tab.id, pageWatchCreate, [cfg], "ISOLATED", 6000);
    if (!payload) throw fail("watch_failed", "could not install page watch observer");
    return { tab: tab.id, payload };
  },

  async watch_poll(msg) {
    const tab = await usableTab(msg);
    const watchId = String(msg.watch_id || "");
    const payload = await run(tab.id, pageWatchPoll, [watchId], "ISOLATED", 4000);
    if (!payload) return { tab: tab.id, payload: JSON.stringify({ ok: false, alive: false, events: [], noise_ignored: 0 }) };
    return { tab: tab.id, payload };
  },

  async watch_remove(msg) {
    const tab = await usableTab(msg);
    const watchId = String(msg.watch_id || "");
    await runSafe(tab.id, pageWatchRemove, [watchId]);
    return { tab: tab.id, ok: true };
  },

  // Every tab, so the agent can ask for one by name. Titles and URLs only, never contents.
  async tabs(msg) {
    const s = await state();
    const all = await chrome.tabs.query({});
    return {
      tabs: all
        .filter((t) => t.url && !/^(chrome|edge|brave|about|devtools|chrome-extension):/.test(t.url))
        .map((t) => ({ tab: t.id, title: t.title || "", url: t.url, mine: owns(s, msg.lane, t.id), approved: (s.approved[t.id] || []).includes(msg.lane), agent: s.owned[t.id] !== undefined })),
    };
  },

  // Sent by diri-cua after the person allowed this tab on Diri's approval card.
  async approve(msg) {
    const s = await state();
    const tabId = Number(msg.tab);
    await chrome.tabs.get(tabId); // throws when closed
    const list = s.approved[tabId] || [];
    if (!list.includes(msg.lane)) list.push(msg.lane);
    s.approved[tabId] = list;
    await save();
    return {};
  },

  // The agent's lease on this tab ended: let the edge light and cursor fade out.
  async release(msg) {
    const s = await state();
    const tabId = Number(msg.tab);
    if (!mayUse(s, msg.lane, tabId)) throw fail("not_agent_tab", "not this agent's tab");
    tabCursors.delete(tabId);
    tabHover.delete(tabId);
    await detach(tabId);
    await runSafe(tabId, pageRelease, []);
    return {};
  },

  async close(msg) {
    const s = await state();
    const tabId = Number(msg.tab);
    if (!owns(s, msg.lane, tabId)) throw fail("not_agent_tab", "only tabs the agent opened can be closed");
    await detach(tabId);
    await chrome.tabs.remove(tabId);
    return {};
  },

  async reload_extension() {
    setTimeout(() => { try { chrome.runtime.reload(); } catch {} }, 40);
    return { reloading: true };
  },
};

async function handle(msg) {
  inflight++;
  const t0 = performance.now();
  const tabOf = (res) => Number((res && res.tab) || msg.tab || 0);
  // Milliseconds only: the trace in Diri splits the round trip with these.
  const took = (tabId) => {
    const x = timing.get(tabId) || {};
    timing.delete(tabId);
    const r = (v) => Math.round((v || 0) * 10) / 10;
    const t = { ext: r(performance.now() - t0) };
    for (const k of TIMED) if (k === "load" || k === "script" || k === "shot" || x[k]) t[k] = r(x[k]);
    return t;
  };
  // Whatever ran in this tab since its last command (the cursor after a load) is not this one's.
  if (inflight === 1) timing.delete(Number(msg.tab));
  try {
    const fn = OPS[msg.op];
    if (!fn) throw fail("bad_op", "unknown command");
    if (msg.op !== "status" && msg.op !== "reload_extension" && !msg.lane) throw fail("bad_lane", "missing lane");
    const res = await fn(msg);
    post(Object.assign({ id: msg.id, ok: true }, res, { t: took(tabOf(res)) }));
  } catch (e) {
    post({ id: msg.id, ok: false, error: String((e && e.message) || e), code: (e && e.code) || "", t: took(tabOf(null)) });
  } finally {
    inflight--;
  }
}

function post(m) {
  // "id" first: the host routes replies by reading it without parsing the whole message.
  if (port) port.postMessage(m);
}

chrome.tabs.onCreated.addListener(async (newTab) => {
  if (newTab.openerTabId === undefined) return;
  const s = await state();
  const lane = s.owned[newTab.openerTabId];
  if (!lane) return;
  s.owned[newTab.id] = lane;
  await markAgentTabs(s);
  const list = spawnedBy.get(newTab.openerTabId);
  if (list && !list.includes(newTab.id)) list.push(newTab.id);
  try {
    const g = await laneGroup(s, lane);
    if (g && g.windowId === newTab.windowId) {
      await chrome.tabs.group({ groupId: g.id, tabIds: [newTab.id] });
    }
  } catch {}
  await save();
  // If Chrome activated the target="_blank" popup, immediately restore the person's active tab.
  if (newTab.active && activeGuard.has(newTab.windowId)) {
    const keepId = activeGuard.get(newTab.windowId);
    if (keepId !== newTab.id) {
      chrome.tabs.update(keepId, { active: true }).catch(() => {});
    }
  }
});

chrome.tabs.onUpdated.addListener((tabId, info) => {
  if (info.status !== "complete") return;
  const cur = tabCursors.get(tabId);
  if (!cur) return;
  runSafe(tabId, pageCursor, ["", cur.nx ?? 0.5, cur.ny ?? 0.28, cur.tint || "", cur.who || "", false, cur.mode || "arrow", "", "", 0, cur]).catch(() => {});
});

chrome.tabs.onRemoved.addListener(async (tabId) => {
  cancelScheduledDetach(tabId);
  screencasts.delete(tabId);
  attached.delete(tabId);
  pendingDialogs.delete(tabId);
  armedDialogs.delete(tabId);
  lifted.delete(tabId);
  tabCursors.delete(tabId);
  tabHover.delete(tabId);
  spawnedBy.delete(tabId);
  const s = await state();
  if (s.owned[tabId] === undefined && s.approved[tabId] === undefined) return;
  delete s.owned[tabId];
  delete s.approved[tabId];
  await save();
});

// Connects whenever the worker starts (browser start, install, or any listener above waking
// it). An open native port keeps the worker alive with no timers; nothing reconnects on a
// schedule after the host goes away.
async function sendHello(p) {
  const ua = navigator.userAgentData;
  const brands = ua ? ua.brands.map((b) => b.brand).filter((b) => !/Not.?A.?Brand/i.test(b)) : [];
  let profile_token = "";
  let profile_label = "";
  try {
    const got = await chrome.storage.local.get(["diri_profile_token", "diri_profile_name"]);
    profile_token = typeof got.diri_profile_token === "string" ? got.diri_profile_token : "";
    profile_label = typeof got.diri_profile_name === "string" ? got.diri_profile_name : "";
    if (!profile_token) {
      const rand = (globalThis.crypto && crypto.randomUUID)
        ? crypto.randomUUID()
        : `${Math.random().toString(36).slice(2)}-${Date.now().toString(36)}`;
      profile_token = `diri-prof-${rand}`;
      await chrome.storage.local.set({ diri_profile_token: profile_token });
    }
  } catch {}
  if (port === p) {
    p.postMessage({ ev: "hello", version: VERSION, brands, profile_token, profile_label });
  }
}

function connect() {
  if (port) return;
  try {
    port = chrome.runtime.connectNative(HOST);
  } catch {
    port = null;
    return;
  }
  const p = port;
  p.onMessage.addListener((msg) => {
    if (msg && typeof msg === "object" && msg.op) handle(msg);
  });
  p.onDisconnect.addListener(() => {
    void chrome.runtime.lastError;
    if (port === p) port = null;
    for (const tid of [...attached]) detach(tid).catch(() => {});
    // If Diri upgraded and asked the old host to exit cleanly (reload_host), reconnect once
    // promptly (rate-limited to 3/min; zero idle polling when connected or when host stays gone).
    const now = Date.now();
    while (reconnectStamps.length && now - reconnectStamps[0] > 60000) reconnectStamps.shift();
    if (reconnectStamps.length < 3) {
      reconnectStamps.push(now);
      setTimeout(() => { if (!port) connect(); }, 250);
    }
  });
  sendHello(p);
}

chrome.runtime.onStartup.addListener(connect);
chrome.runtime.onInstalled.addListener(connect);
connect();
// Match the early timers to the tabs agents own now (none after an update or reload).
state().then(markAgentTabs);

// ── Injected Background-Tab-Safe Reactive Watch Helpers (`cua_watch`) ────────
function pageWatchCreate(cfg) {
  const W = (window.__diriWatches = window.__diriWatches || {});
  const BUILTIN = [
    "is typing", "are typing", "typing...", "typing\u2026", "\u2022\u2022\u2022",
    "sending...", "sending\u2026", "arriving in", "min away", "mins away", "minutes away", "just now",
  ];
  const RECEIPT = new Set(["sending", "delivered", "seen", "read", "sent", "typing", "online", "active now", "5g", "lte", "wi-fi"]);
  const CUSTOM = (cfg.ignore || []).map((s) => String(s || "").trim().toLowerCase()).filter(Boolean);
  const useChat = !!cfg.chat_noise;
  const norm = (s) => String(s || "").replace(/\s+/g, " ").trim();
  const isDots = (s) => /^[\s.\u2022\u00b7\u2026\u25cf\u25cb]+$/.test(s);
  const isClock = (l) => /^\d{1,2}:\d{2}(?::\d{2})?(?:\s*[ap]m)?$/i.test(l);
  const isRel = (l) =>
    l === "just now" || l === "now" || l === "today" || l === "yesterday" ||
    /^\d{1,4}\s*(s|sec|secs|second|seconds|m|min|mins|minute|minutes|h|hr|hrs|hour|hours|d|day|days)(\s+ago)?$/i.test(l);

  const isNoise = (raw) => {
    const t = norm(raw);
    if (!t || isDots(t)) return true;
    const l = t.toLowerCase();
    for (const p of CUSTOM) { if (l.includes(p)) return true; }
    if (!useChat) return false;
    for (const p of BUILTIN) { if (l.includes(p)) return true; }
    if (RECEIPT.has(l)) return true;
    for (const r of RECEIPT) {
      if (l.startsWith(r + " ")) {
        const tail = l.slice(r.length + 1).trim();
        if (isClock(tail) || isRel(tail)) return true;
      }
    }
    return isClock(l) || isRel(l);
  };

  const resolveRoots = () => {
    let doc = document;
    if (cfg.iframe_selector) {
      const sels = String(cfg.iframe_selector).split(",").map((s) => s.trim()).filter(Boolean);
      for (const s of sels) {
        try {
          const fr = document.querySelector(s);
          if (fr && fr.contentDocument) { doc = fr.contentDocument; break; }
        } catch {}
      }
    }
    if (cfg.selector) {
      const sels = String(cfg.selector).split(",").map((s) => s.trim()).filter(Boolean);
      for (const s of sels) {
        try {
          const el = doc.querySelector(s);
          if (el) return { doc, root: el };
        } catch {}
      }
    }
    return { doc, root: doc.body || doc.documentElement };
  };

  const isVisible = (el) => {
    if (!el || el.nodeType !== 1) return true;
    if (el.hidden || el.getAttribute("aria-hidden") === "true") return false;
    const tag = el.tagName;
    if (tag === "SCRIPT" || tag === "STYLE" || tag === "NOSCRIPT" || tag === "TEMPLATE") return false;
    try {
      const cs = (el.ownerDocument.defaultView || window).getComputedStyle(el);
      if (cs && (cs.display === "none" || cs.visibility === "hidden" || cs.opacity === "0")) return false;
    } catch {}
    return true;
  };

  const inRoi = (el) => {
    if (!cfg.roi || cfg.roi.length !== 4) return true;
    try {
      const vw = Math.max(1, window.innerWidth || document.documentElement.clientWidth || 1280);
      const vh = Math.max(1, window.innerHeight || document.documentElement.clientHeight || 800);
      const r = el.getBoundingClientRect();
      if (r.width === 0 && r.height === 0) return false;
      const cx = (r.left + r.width * 0.5) / vw;
      const cy = (r.top + r.height * 0.5) / vh;
      return cx >= cfg.roi[0] && cx <= cfg.roi[0] + cfg.roi[2] && cy >= cfg.roi[1] && cy <= cfg.roi[1] + cfg.roi[3];
    } catch { return true; }
  };

  const extractLines = (root) => {
    const raw = [];
    const senderMap = {};
    if (!root) return { lines: [], noise: 0, senderMap };
    if (cfg.roi && cfg.roi.length === 4) {
      const walker = (root.ownerDocument || document).createTreeWalker(root, NodeFilter.SHOW_TEXT);
      let n;
      while ((n = walker.nextNode())) {
        const p = n.parentElement;
        if (!p || !isVisible(p) || !inRoi(p)) continue;
        const t = norm(n.nodeValue);
        if (t) raw.push(t);
      }
    } else {
      const txt = typeof root.innerText === "string" ? root.innerText : (root.textContent || "");
      for (const line of txt.split(/\r?\n/)) {
        const t = norm(line);
        if (t) raw.push(t);
      }
    }
    try {
      const items = root.querySelectorAll("[data-sender], [data-author], .message, .msg, [role='listitem']");
      for (const it of items) {
        const snd = it.getAttribute("data-sender") || it.getAttribute("data-author") || (it.querySelector(".sender, .author, [data-qa='message_sender']")?.textContent || "");
        const st = norm(snd);
        if (st) {
          const body = norm(it.innerText || it.textContent || "");
          for (const bl of body.split(/\r?\n/)) {
            const nb = norm(bl);
            if (nb && nb !== st) senderMap[nb] = st;
          }
        }
      }
    } catch {}
    const lines = [];
    let noise = 0;
    for (const r of raw) {
      if (isNoise(r)) { noise++; continue; }
      lines.push(r);
    }
    return { lines, noise, senderMap };
  };

  const readBadge = (doc) => {
    const parts = [];
    const tm = String(document.title || "").match(/^\((\d+)\)/);
    if (tm) parts.push("title:" + tm[1]);
    try {
      const els = (doc || document).querySelectorAll('[aria-label*="unread" i], [data-qa*="unread" i], .unread-badge, .unread-count');
      for (const el of els) {
        if (!isVisible(el)) continue;
        const t = norm(el.getAttribute("aria-label") || el.textContent || "");
        if (t) parts.push(t);
      }
    } catch {}
    return parts.join(" | ");
  };

  const diffAdded = (base, cur) => {
    const used = new Array(base.length).fill(false);
    const added = [];
    for (const line of cur) {
      let ok = false;
      for (let i = 0; i < base.length; i++) {
        if (!used[i] && base[i] === line) { used[i] = true; ok = true; break; }
      }
      if (!ok) added.push(line);
    }
    return added;
  };

  const prev = W[cfg.watch_id];
  if (prev) {
    try { prev.mo && prev.mo.disconnect(); } catch {}
    try { prev.headMo && prev.headMo.disconnect(); } catch {}
    if (prev.timer) clearTimeout(prev.timer);
  }

  const { doc, root } = resolveRoots();
  const init = extractLines(root);
  const initBadge = readBadge(doc);
  const st = {
    cfg, doc, root,
    baseline: init.lines,
    baseBadge: initBadge,
    pending: false,
    pendingSince: 0,
    noiseIgnored: 0,
    lastNoiseSeen: init.noise,
    queue: [],
    timer: null,
    mo: null,
    headMo: null,
    checkAndSchedule: null,
    flushIfSettled: null,
  };

  const commitEvent = (added, badgeNow, senderMap) => {
    const mt = norm(cfg.match_text).toLowerCase();
    if (mt) {
      const hit = added.some((l) => l.toLowerCase().includes(mt)) || (cfg.trigger === "unread_badge" && badgeNow.toLowerCase().includes(mt));
      if (!hit) return;
    }
    let sender = "";
    for (const l of added) {
      if (senderMap && senderMap[l]) { sender = senderMap[l]; break; }
      const ci = l.indexOf(": ");
      if (ci > 0 && ci <= 28 && !l.slice(0, ci).includes("http")) { sender = l.slice(0, ci).trim(); break; }
    }
    const text = cfg.trigger === "unread_badge" && added.length === 0 ? badgeNow : added.join("\n");
    const ev = {
      added_lines: cfg.trigger === "unread_badge" && added.length === 0 ? [badgeNow] : added,
      new_text: text,
      sender,
      title: document.title || "",
      url: location.href || "",
      timestamp_ms: Date.now(),
      noise_ignored: st.noiseIgnored,
    };
    if (st.queue.length >= 64) st.queue.shift();
    st.queue.push(ev);
  };

  const evaluateNow = () => {
    if (!st.root || !st.root.isConnected) {
      const r = resolveRoots();
      st.doc = r.doc; st.root = r.root;
    }
    const cur = extractLines(st.root);
    if (cur.noise > st.lastNoiseSeen) {
      st.noiseIgnored += (cur.noise - st.lastNoiseSeen);
    }
    st.lastNoiseSeen = cur.noise;
    const badge = readBadge(st.doc);
    if (cfg.trigger === "unread_badge") {
      if (badge !== st.baseBadge && badge.length > 0) {
        return { changed: true, added: [badge], clean: cur.lines, badge, senderMap: cur.senderMap, noiseOnly: false };
      }
      return { changed: false, added: [], clean: cur.lines, badge, senderMap: cur.senderMap, noiseOnly: false };
    }
    const added = diffAdded(st.baseline, cur.lines);
    let changed = added.length > 0;
    let outAdded = added;
    if (!changed && (cfg.trigger === "text_changed" || cfg.trigger === "state_changed")) {
      if (cur.lines.join("\n") !== st.baseline.join("\n")) {
        changed = true;
        outAdded = cur.lines.length > 0 ? cur.lines : ["(cleared)"];
      }
    }
    const noiseOnly = !changed && cur.noise > 0;
    return { changed, added: outAdded, clean: cur.lines, badge, senderMap: cur.senderMap, noiseOnly };
  };

  st.flushIfSettled = (forceCheck) => {
    const now = Date.now();
    if (st.pending) {
      if (now - st.pendingSince < Math.max(0, Number(cfg.settle_ms) || 0)) return;
      if (st.timer) { clearTimeout(st.timer); st.timer = null; }
      st.pending = false;
      const ev = evaluateNow();
      if (ev.changed) {
        st.baseline = ev.clean;
        st.baseBadge = ev.badge;
        commitEvent(ev.added, ev.badge, ev.senderMap);
      } else {
        st.noiseIgnored++;
      }
      return;
    }
    if (forceCheck) {
      const ev = evaluateNow();
      if (ev.changed) {
        const settle = Math.max(0, Number(cfg.settle_ms) || 0);
        if (settle === 0) {
          st.baseline = ev.clean;
          st.baseBadge = ev.badge;
          commitEvent(ev.added, ev.badge, ev.senderMap);
        } else {
          st.pending = true;
          st.pendingSince = now;
          st.timer = setTimeout(() => st.flushIfSettled(false), settle);
        }
      }
    }
  };

  st.checkAndSchedule = () => {
    const ev = evaluateNow();
    if (!ev.changed) {
      if (ev.noiseOnly) st.noiseIgnored++;
      if (st.pending) {
        if (st.timer) { clearTimeout(st.timer); st.timer = null; }
        st.pending = false;
        st.noiseIgnored++;
      }
      return;
    }
    const settle = Math.max(0, Number(cfg.settle_ms) || 0);
    if (settle === 0) {
      st.baseline = ev.clean;
      st.baseBadge = ev.badge;
      commitEvent(ev.added, ev.badge, ev.senderMap);
      return;
    }
    st.pending = true;
    st.pendingSince = Date.now();
    if (st.timer) clearTimeout(st.timer);
    st.timer = setTimeout(() => st.flushIfSettled(false), settle);
  };

  try {
    st.mo = new MutationObserver(() => st.checkAndSchedule());
    if (st.root) {
      st.mo.observe(st.root, { subtree: true, childList: true, characterData: true, attributes: cfg.trigger === "unread_badge" });
    }
    if (cfg.trigger === "unread_badge" && document.head) {
      st.headMo = new MutationObserver(() => st.checkAndSchedule());
      st.headMo.observe(document.head, { subtree: true, childList: true, characterData: true });
    }
  } catch {}

  W[cfg.watch_id] = st;
  return JSON.stringify({
    ok: true,
    title: document.title || "",
    url: location.href || "",
    baseline_lines: st.baseline,
    badge: st.baseBadge,
    matched_selector: !!(cfg.selector && st.root && st.root !== document.body && st.root !== document.documentElement),
  });
}

function pageWatchPoll(watchId) {
  const W = window.__diriWatches || {};
  const st = W[watchId];
  if (!st) return JSON.stringify({ ok: false, alive: false, events: [], noise_ignored: 0 });
  st.flushIfSettled(true);
  const events = st.queue.splice(0, st.queue.length);
  return JSON.stringify({
    ok: true,
    alive: true,
    title: document.title || "",
    url: location.href || "",
    events,
    noise_ignored: st.noiseIgnored,
    pending: !!st.pending,
  });
}

function pageWatchRemove(watchId) {
  const W = window.__diriWatches || {};
  const st = W[watchId];
  if (!st) return JSON.stringify({ ok: true });
  try { st.mo && st.mo.disconnect(); } catch {}
  try { st.headMo && st.headMo.disconnect(); } catch {}
  if (st.timer) clearTimeout(st.timer);
  delete W[watchId];
  return JSON.stringify({ ok: true });
}
