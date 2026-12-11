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
//     debugger is attached only for steps that ask for trusted input, and for screenshots,
//     and detached when the batch ends.
//   - Idle means no timers: no keepalive, no polling, no alarms. Waits use timers only while a
//     command runs. __diriIdle() reports what is pending, for tests.
//   - Nothing here reads cookies or passwords, and page text is never logged.

const HOST = "dev.diri.odin";
const VERSION = chrome.runtime.getManifest().version;

let port = null;
let timers = 0; // live timers started by sleep() / withTimeout()
let inflight = 0; // commands being handled
const attached = new Set(); // tabs the debugger is attached to right now

// ── Ownership (survives service-worker restarts, cleared with the browser session) ──

let st = null; // { owned: {tabId: lane}, approved: {tabId: [lane]}, groups: {lane: groupId} }

async function state() {
  if (st) return st;
  const got = await chrome.storage.session.get("diri");
  st = got.diri || { owned: {}, approved: {}, groups: {} };
  return st;
}

function save() {
  return chrome.storage.session.set({ diri: st });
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
  const INTER = 'a[href],button,input:not([type=hidden]),select,textarea,summary,[role=button],[role=link],[role=tab],[role=checkbox],[role=radio],[role=menuitem],[role=option],[role=switch],[role=combobox],[role=textbox],[role=searchbox],[contenteditable=""],[contenteditable=true]';
  const FIELD = 'input:not([type=hidden]):not([type=submit]):not([type=button]):not([type=reset]),select,textarea,[contenteditable=""],[contenteditable=true],[role=textbox],[role=searchbox],[role=combobox]';
  const SKIP = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEMPLATE: 1, HEAD: 1, META: 1, LINK: 1, svg: 1, SVG: 1 };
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
    if (e.checkVisibility) return e.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true });
    const cs = getComputedStyle(e);
    return cs.display !== 'none' && cs.visibility !== 'hidden';
  };
  const ref = (e) => {
    let id = e.getAttribute('data-diri-ref');
    if (!id) { id = 'e' + (++n); e.setAttribute('data-diri-ref', id); }
    return id;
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
    return e.isContentEditable ? 'textbox' : 'el';
  };
  const name = (e) => {
    let s = e.getAttribute('aria-label') || '';
    if (!s && e.labels && e.labels.length) s = e.labels[0].innerText;
    if (!s && e.tagName !== 'INPUT' && e.tagName !== 'TEXTAREA' && e.tagName !== 'SELECT') s = e.innerText;
    if (!s) s = e.getAttribute('placeholder') || e.getAttribute('title') || e.getAttribute('alt') || '';
    if (!s && e.tagName === 'INPUT' && /^(submit|button|reset)$/i.test(e.type)) s = e.value;
    return cut(clean(s), 100);
  };
  const control = (e) => {
    let s = '@' + ref(e) + ' ' + kind(e);
    const l = name(e);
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
    if (e.checked) s += ' checked';
    if (e.disabled) s += ' disabled';
    if (document.activeElement === e) s += ' focused';
    return s;
  };
  const inline = (e) => {
    let s = '';
    for (const c of e.childNodes) {
      if (c.nodeType === 3) { s += c.data; continue; }
      if (c.nodeType !== 1 || SKIP[c.tagName] || !shown(c)) continue;
      if (c.matches(INTER)) s += ' [' + (name(c) || kind(c)) + '](@' + ref(c) + ') ';
      else s += ' ' + inline(c) + ' ';
    }
    return s;
  };
  const walk = (e) => {
    if (out.length > 1500 || SKIP[e.tagName] || !shown(e)) return;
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
    if (e.matches(INTER)) { out.push(control(e)); return; }
    // Fast textContent check avoids O(N^2) innerText layout reflows on empty containers.
    const rawTxt = clean(e.textContent);
    if (!rawTxt && !e.querySelector(FIELD + ',iframe,canvas')) return;
    const h = /^H([1-6])$/.exec(e.tagName);
    const row = /^(LI|P|TR|TD|TH|DT|DD|LABEL|H[1-6]|FIGCAPTION|BLOCKQUOTE)$/.test(e.tagName) || !e.querySelector('h1,h2,h3,h4,h5,h6,p,li,tr,ul,ol,table');
    if (row && e !== document.body && !e.querySelector(FIELD + ',iframe,canvas') && rawTxt.length <= 240 && e.querySelectorAll(INTER).length <= 4) {
      const pre = h ? '#'.repeat(+h[1]) + ' ' : (e.tagName === 'LI' ? '- ' : '');
      const line = cut(clean(inline(e)), 400);
      if (line && line !== out[out.length - 1]) out.push(pre + line);
      return;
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
  if (document.body) walk(document.body);
  window.__diriRefN = n;
  return document.title + '\n' + location.href + '\n' + out.join('\n');
}

// How long the DOM has been quiet, and whether the document finished loading.
function pageQuiet() {
  if (!window.__diriMO) {
    window.__diriLast = performance.now();
    window.__diriMO = new MutationObserver(() => { window.__diriLast = performance.now(); });
    window.__diriMO.observe(document, { subtree: true, childList: true, characterData: true });
  }
  return { ready: document.readyState, quiet: performance.now() - window.__diriLast, href: location.href };
}

// Page timers in background tabs: Chrome wakes hidden pages' timers about once a second, so a
// page that renders 150 ms after load takes up to a second in an agent tab. timers.js runs in
// the page's own world before its scripts and keeps a list of short timers (and counts fetches
// in flight); while a command waits on the page, the worker's settle loop calls pagePump to
// run the timers that are due. When no command runs, nothing pumps and the browser's own
// timers fire as usual.
function pagePump() {
  const T = window.__diriT;
  if (!T) return { timers: 0, fetches: 0, sinceLoad: 1e9 };
  for (let round = 0; round < 50; round++) {
    const now = performance.now();
    let ran = false;
    for (const [id, t] of [...T.q]) {
      if (t.due > now) continue;
      T.q.delete(id);
      T.ct.call(window, id);
      ran = true;
      try { t.fn.apply(window, t.a); } catch (e) { setTimeout(() => { throw e; }); }
    }
    if (!ran) break;
  }
  const now = performance.now();
  let soon = 0;
  for (const t of T.q.values()) if (t.due - now < 1000) soon++;
  return { timers: soon, fetches: T.f, sinceLoad: T.loaded ? now - T.loaded : 0 };
}

// Draws the agent cursor along a Cubic Bezier signature_arc with MinJerk easing,
// Arrow <-> I-beam caret morph on typing, click squish, impact ripple, target highlight,
// and persistent visibility across multi-second LLM thinking gaps (zero JS timers).
function pageCursor(sel, nx, ny, tint, who, click, typing) {
  const findEl = (s) => {
    if (!s) return null;
    let el = document.querySelector(s);
    if (el) return el;
    for (const fr of document.querySelectorAll('iframe')) {
      try { el = fr.contentDocument && fr.contentDocument.querySelector(s); if (el) return el; } catch {}
    }
    return null;
  };
  let x, y, w = 1, h = 1, rx = 0, ry = 0;
  const e = sel ? findEl(sel) : (typing && document.activeElement && document.activeElement !== document.body && document.activeElement !== document.documentElement ? document.activeElement : null);
  if (sel && !e) return { missing: true };
  if (e) {
    let r = e.getBoundingClientRect();
    if (r.top < 0 || r.bottom > innerHeight || r.left < 0 || r.right > innerWidth) {
      e.scrollIntoView({ block: 'nearest', inline: 'nearest' });
      r = e.getBoundingClientRect();
    }
    rx = r.left; ry = r.top; w = r.width; h = r.height;
    x = r.left + r.width / 2; y = r.top + r.height / 2;
  } else {
    const existing = document.getElementById('__diri_cursor');
    if (typing && existing && existing.__pos) {
      x = existing.__pos.x; y = existing.__pos.y;
    } else {
      x = innerWidth * nx; y = innerHeight * ny;
    }
  }
  let host = document.getElementById('__diri_cursor');
  if (!host) {
    host = document.createElement('div');
    host.id = '__diri_cursor';
    host.setAttribute('aria-hidden', 'true');
    host.style.cssText = 'position:fixed;inset:0;pointer-events:none;z-index:2147483647;';
    const sh = host.attachShadow({ mode: 'closed' });
    sh.innerHTML = '<style>' +
      '@keyframes dblink{0%,100%{opacity:1}50%{opacity:.28}}' +
      '.wrap{position:fixed;inset:0;opacity:1}' +
      '.p{position:fixed;top:0;left:0;display:flex;align-items:flex-start;gap:4px;will-change:transform}' +
      '.ic{position:relative;width:16px;height:22px}' +
      '.svg,.ib{position:absolute;top:0;left:0;transform-origin:1px 1px;filter:drop-shadow(0 1px 2px rgba(0,0,0,.32));transition:transform 170ms cubic-bezier(.22,1,.36,1),opacity 170ms ease}' +
      '.ib{opacity:0;transform:scale(.65);transform-origin:6px 10px}' +
      '.p.typing .svg{opacity:0;transform:scale(.55)}' +
      '.p.typing .ib{opacity:1;transform:scale(1);animation:dblink 1.05s ease-in-out .22s infinite}' +
      '.l{font:600 10.5px/1.2 -apple-system,system-ui,sans-serif;color:#fff;padding:2px 6px;border-radius:4px;margin-top:15px;white-space:nowrap}' +
      '.l:empty{display:none}' +
      '.r{position:fixed;width:28px;height:28px;margin:-14px 0 0 -14px;border-radius:50%;border:2px solid currentColor;opacity:0}' +
      '.box{position:fixed;border:1.5px solid currentColor;border-radius:5px;opacity:0}' +
      '.arc{position:fixed;inset:0;width:100vw;height:100vh;overflow:visible}' +
      '</style>' +
      '<div class="wrap">' +
      '<div class="box"></div>' +
      '<svg class="arc"><path fill="none" stroke-width="1.5" stroke-linecap="round" opacity="0"/></svg>' +
      '<div class="r"></div>' +
      '<div class="p"><span class="ic"><svg class="svg" width="16" height="22" viewBox="0 0 16 22"><path d="M1 1v17l4.2-3.8L8 20.6l2.7-1.2L8 13.2h5.6L1 1z" fill="currentColor" stroke="#fff" stroke-width="1.4" stroke-linejoin="round"/></svg><svg class="ib" width="12" height="20" viewBox="0 0 12 20"><path d="M1.5 1.5h9v1.8H6.9v13.4h3.6v1.8h-9v-1.8h3.6V3.3H1.5V1.5z" fill="currentColor" stroke="#fff" stroke-width="1.2" stroke-linejoin="round"/></svg></span><span class="l"></span></div>' +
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
    p.classList.toggle('typing', !!typing);
    const prev = host.__pos;
    host.__pos = { x, y };

    // Pure-CSS persistent visibility across multi-second LLM thinking gaps (fades after 45 s idle, 0 JS timers).
    wrap.getAnimations().forEach((a) => a.cancel());
    wrap.animate([{ opacity: 1, offset: 0 }, { opacity: 1, offset: 0.99 }, { opacity: 0, offset: 1 }], { duration: 45000, fill: 'forwards' });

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
    if (click) {
      const hitDelay = Math.round(dur * 0.9);
      if (!reduce) {
        svg.animate([{ transform: 'scale(1)' }, { transform: 'scale(0.88)', offset: 0.35 }, { transform: 'scale(1)' }], { duration: 200, delay: hitDelay });
      }
      ring.style.color = col; ring.style.left = x + 'px'; ring.style.top = y + 'px';
      ring.animate([{ opacity: 0.85, transform: 'scale(.3)' }, { opacity: 0, transform: 'scale(1.38)' }], { duration: 300, delay: hitDelay, easing: 'ease-out' });
    }
    if (sel && w > 2 && h > 2) {
      box.style.color = col; box.style.left = (rx - 2) + 'px'; box.style.top = (ry - 2) + 'px';
      box.style.width = (w + 4) + 'px'; box.style.height = (h + 4) + 'px';
      box.animate([{ opacity: 0.7 }, { opacity: 0 }], { duration: 600, easing: 'ease-in' });
    }
  }
  return { x, y, w, h, vw: innerWidth, vh: innerHeight };
}

// One step in the page with synthetic DOM events. Returns "" or an error.
function pageStep(step, sel) {
  const e = sel ? document.querySelector(sel) : null;
  if (sel && !e) return { err: 'missing' };
  const fire = (t, type, init, Ctor) => t.dispatchEvent(new Ctor(type, Object.assign({ bubbles: true, cancelable: true, composed: true }, init)));
  const keyInfo = (k) => {
    const map = { enter: ['Enter', 'Enter', 13], return: ['Enter', 'Enter', 13], tab: ['Tab', 'Tab', 9], escape: ['Escape', 'Escape', 27], esc: ['Escape', 'Escape', 27], backspace: ['Backspace', 'Backspace', 8], delete: ['Delete', 'Delete', 46], space: [' ', 'Space', 32], arrowdown: ['ArrowDown', 'ArrowDown', 40], down: ['ArrowDown', 'ArrowDown', 40], arrowup: ['ArrowUp', 'ArrowUp', 38], up: ['ArrowUp', 'ArrowUp', 38], arrowleft: ['ArrowLeft', 'ArrowLeft', 37], left: ['ArrowLeft', 'ArrowLeft', 37], arrowright: ['ArrowRight', 'ArrowRight', 39], right: ['ArrowRight', 'ArrowRight', 39], pagedown: ['PageDown', 'PageDown', 34], pageup: ['PageUp', 'PageUp', 33], home: ['Home', 'Home', 36], end: ['End', 'End', 35] };
    const m = map[String(k).toLowerCase()];
    if (m) return { key: m[0], code: m[1], keyCode: m[2] };
    return { key: k, code: k.length === 1 ? 'Key' + k.toUpperCase() : k, keyCode: k.length === 1 ? k.toUpperCase().charCodeAt(0) : 0 };
  };
  const setValue = (el, v) => {
    const proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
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
  const placeCaret = (el, mode) => {
    if (!el) return;
    if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') {
      if (document.activeElement !== el) el.focus({ preventScroll: true });
      const n = el.value.length;
      if (mode === 'start') { try { el.setSelectionRange(0, 0); } catch {} }
      else if (mode === 'end') { try { el.setSelectionRange(n, n); } catch {} }
      return;
    }
    if (el.isContentEditable) {
      const activeInside = document.activeElement === el || (document.activeElement && el.contains(document.activeElement));
      if (!activeInside) el.focus({ preventScroll: true });
      const s = window.getSelection();
      if (!s) return;
      if (mode === 'insert' && s.rangeCount > 0 && s.anchorNode && el.contains(s.anchorNode)) return;
      const r = document.createRange();
      r.selectNodeContents(el);
      r.collapse(mode === 'start');
      s.removeAllRanges();
      s.addRange(r);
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
    const ok = typeof document.execCommand === 'function' && document.execCommand('insertText', false, text);
    if (!ok && el && el.isContentEditable) {
      const s = window.getSelection();
      if (s && s.rangeCount > 0) {
        const r = s.getRangeAt(0);
        r.deleteContents();
        const tn = document.createTextNode(text);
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
      if (html && typeof document.execCommand === 'function' && document.execCommand('insertHTML', false, html)) {
        return true;
      }
      insert(t, text, 'insertFromPaste');
      return true;
    }
    return false;
  };
  const press = (name, mods, st) => {
    const k = keyInfo(name);
    const t = document.activeElement || document.body;
    const init = Object.assign({ key: k.key, code: k.code, keyCode: k.keyCode, which: k.keyCode }, { shiftKey: !!(mods & 1), ctrlKey: !!(mods & 2), altKey: !!(mods & 4), metaKey: !!(mods & 8) });
    const go = fire(t, 'keydown', init, KeyboardEvent);
    const low = k.key.toLowerCase();
    const isPaste = low === 'v' && ((mods & 8) || (mods & 2)) && !(mods & 4);
    const isSelectAll = low === 'a' && ((mods & 8) || (mods & 2)) && !(mods & 5);
    if (go && isPaste) {
      doPaste(t, st && st.clipboard, st && st.clipboard_html, !!(mods & 1));
    } else if (go && isSelectAll) {
      if (t.select) t.select();
      else if (t.isContentEditable && typeof document.execCommand === 'function') document.execCommand('selectAll');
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
      const s = t.selectionStart, en = t.selectionEnd;
      if (s !== en) setValue(t, t.value.slice(0, s) + t.value.slice(en));
      else if (s > 0) setValue(t, t.value.slice(0, s - 1) + t.value.slice(s));
      fire(t, 'input', { inputType: 'deleteContentBackward' }, InputEvent);
    } else if (go && k.key === 'Backspace' && t.isContentEditable) document.execCommand('delete');
    if (go && k.key === 'Tab') {
      const f = [...document.querySelectorAll('a[href],button,input,select,textarea,[tabindex]:not([tabindex="-1"])')].filter((x) => !x.disabled && x.getClientRects().length);
      const i = f.indexOf(t);
      const nx = f[(i + ((mods & 1) ? -1 : 1) + f.length) % f.length];
      if (nx) nx.focus();
    }
    fire(t, 'keyup', init, KeyboardEvent);
  };
  switch (step.op) {
    case 'click': {
      const t = e || document.elementFromPoint(step.x, step.y) || document.body;
      const r = t.getBoundingClientRect();
      const pt = { clientX: r.left + r.width / 2, clientY: r.top + r.height / 2, button: step.right ? 2 : 0, view: window };
      fire(t, 'pointerover', pt, PointerEvent); fire(t, 'mouseover', pt, MouseEvent);
      fire(t, 'pointerdown', pt, PointerEvent); fire(t, 'mousedown', pt, MouseEvent);
      if (t.focus) t.focus({ preventScroll: true });
      fire(t, 'pointerup', pt, PointerEvent); fire(t, 'mouseup', pt, MouseEvent);
      if (step.right) { fire(t, 'contextmenu', pt, MouseEvent); return {}; }
      t.click();
      if (step.double) { t.click(); fire(t, 'dblclick', Object.assign({ detail: 2 }, pt), MouseEvent); }
      return {};
    }
    case 'fill':
    case 'type': {
      const t = e || document.activeElement;
      if (!t) return { err: 'nothing is focused' };
      const mode = fillMode(step);
      if (t.tagName === 'SELECT') {
        t.focus({ preventScroll: true });
        const o = [...t.options].find((o) => o.value === step.text || o.text.trim() === step.text);
        if (!o) return { err: 'no-option' };
        t.value = o.value;
        fire(t, 'input', {}, Event); fire(t, 'change', {}, Event);
      } else if (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA') {
        if (t.type === 'checkbox' || t.type === 'radio') { t.focus({ preventScroll: true }); t.click(); }
        else if (mode === 'replace') {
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
        if (mode === 'replace') {
          t.focus({ preventScroll: true });
          document.execCommand('selectAll');
          if (step.text) insert(t, step.text); else document.execCommand('delete');
        } else {
          placeCaret(t, mode);
          if (step.text) insert(t, step.text);
        }
      } else return { err: 'not a text field' };
      if (step.submit) press('Enter', 0);
      return {};
    }
    case 'key':
    case 'press':
      press(step.key || 'Enter', step.mods || 0, step);
      return {};
    case 'hover': {
      const t = e || document.elementFromPoint(step.x, step.y) || document.body;
      const r = t.getBoundingClientRect();
      const pt = { clientX: r.left + r.width / 2, clientY: r.top + r.height / 2, view: window };
      fire(t, 'pointerover', pt, PointerEvent); fire(t, 'mouseover', pt, MouseEvent);
      fire(t, 'pointerenter', pt, PointerEvent); fire(t, 'mouseenter', pt, MouseEvent);
      fire(t, 'pointermove', pt, PointerEvent); fire(t, 'mousemove', pt, MouseEvent);
      return {};
    }
    case 'clear': {
      const t = e || document.activeElement;
      if (!t) return { err: 'nothing is focused' };
      t.focus({ preventScroll: true });
      if (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA') {
        setValue(t, '');
        fire(t, 'input', { inputType: 'deleteContentBackward' }, InputEvent);
        fire(t, 'change', {}, Event);
      } else if (t.isContentEditable) {
        document.execCommand('selectAll');
        document.execCommand('delete');
      }
      return {};
    }
    case 'scroll_to': {
      if (e) e.scrollIntoView({ block: 'center', inline: 'center' });
      return {};
    }
    case 'select': {
      const t = e || document.activeElement;
      if (!t || t.tagName !== 'SELECT') return { err: 'not a select element' };
      const want = String(step.text || '').toLowerCase();
      const o = [...t.options].find((o) => o.value.toLowerCase() === want || o.text.trim().toLowerCase() === want);
      if (!o) return { err: 'no-option' };
      t.value = o.value;
      fire(t, 'input', {}, Event); fire(t, 'change', {}, Event);
      return {};
    }
    case 'scroll':
      (e || window).scrollBy(step.dx || 0, step.dy || 600);
      return {};
    case 'text':
      return { has: (document.body ? document.body.innerText : '').toLowerCase().includes(String(step.text).toLowerCase()) };
  }
  return { err: 'unsupported step' };
}

// ── Timing (Diri's local trace: where a command spent its time; no page content) ──

const timing = new Map(); // tabId -> { load, script, shot, busy }

function tm(tabId) {
  let x = timing.get(tabId);
  if (!x) {
    x = { load: 0, script: 0, shot: 0, busy: 0 };
    timing.set(tabId, x);
  }
  return x;
}

// Time inside a load wait is load, even when the wait runs page scripts.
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

// ── Running page scripts ──

async function run(tabId, func, args = [], world = "ISOLATED") {
  return await timed(tabId, "script", async () => {
    const [r] = await chrome.scripting.executeScript({ target: { tabId }, func, args, world });
    return r ? r.result : undefined;
  });
}

// The tab may be between documents; one retry after it loads.
async function runSafe(tabId, func, args = []) {
  try {
    return await run(tabId, func, args);
  } catch {
    await waitLoad(tabId, 5000);
    return await run(tabId, func, args);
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
  await withTimeout(done, cap);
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
    let q, p;
    try {
      const tab = await chrome.tabs.get(tabId);
      if (tab.status !== "complete") {
        await waitLoad(tabId, Math.max(50, capMs - (performance.now() - t0)));
        continue;
      }
      p = await run(tabId, pagePump, [], "MAIN");
      q = await run(tabId, pageQuiet);
    } catch {
      await sleep(20);
      continue;
    }
    let need = quietMs;
    let busy = !q || q.ready !== "complete";
    if (p && p.sinceLoad < 1e9) {
      // The page's own timers and fetches tell "still building" from "done"; once idle,
      // a short quiet is enough.
      busy = busy || p.fetches > 0 || (p.timers > 0 && p.sinceLoad < 1500);
      need = Math.min(quietMs, 35);
    }
    if (!busy && q.quiet >= need) return;
    await sleep(busy ? 10 : Math.max(10, Math.min(40, need - q.quiet)));
  }
}

// Per-tab timer injection ONLY for the owned agent tab: never registers a host-wide
// content script, so the user's own tabs on Gmail/GitHub are NEVER touched and parallel
// agents on the same origin never collide.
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

// ── Debugger (trusted input, screenshots): attached for one batch, then detached ──

async function attach(tabId) {
  if (attached.has(tabId)) return;
  await chrome.debugger.attach({ tabId }, "1.3");
  attached.add(tabId);
}

async function detach(tabId) {
  if (!attached.has(tabId)) return;
  attached.delete(tabId);
  try {
    await chrome.debugger.detach({ tabId });
  } catch {}
}

chrome.debugger.onDetach.addListener((src) => attached.delete(src.tabId));

function cdp(tabId, method, params = {}) {
  return chrome.debugger.sendCommand({ tabId }, method, params);
}

const CDP_KEYS = { Enter: [13, "\r"], Tab: [9, ""], Escape: [27, ""], Backspace: [8, ""], Delete: [46, ""], ArrowDown: [40, ""], ArrowUp: [38, ""], ArrowLeft: [37, ""], ArrowRight: [39, ""], PageDown: [34, ""], PageUp: [33, ""], Home: [36, ""], End: [35, ""], " ": [32, " "] };
const KEY_ALIASES = { enter: "Enter", return: "Enter", tab: "Tab", escape: "Escape", esc: "Escape", backspace: "Backspace", delete: "Delete", space: " ", down: "ArrowDown", up: "ArrowUp", left: "ArrowLeft", right: "ArrowRight", arrowdown: "ArrowDown", arrowup: "ArrowUp", arrowleft: "ArrowLeft", arrowright: "ArrowRight", pagedown: "PageDown", pageup: "PageUp", home: "Home", end: "End" };

async function cdpKey(tabId, name, mods) {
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

function refSel(ref) {
  if (!ref) return "";
  const r = String(ref).replace(/^@/, "");
  if (!/^e\d+$/.test(r)) return "";
  return `[data-diri-ref="${r}"]`;
}

async function snapshotOf(tabId) {
  return await runSafe(tabId, pageSnapshot);
}

async function doStep(tab, msg, step, trusted) {
  const tabId = tab.id;
  const sel = refSel(step.ref);
  if (step.ref && !sel) return `${step.ref} is not a page ref; use @eN from the snapshot`;
  switch (step.op) {
    case "goto": {
      if (step.url === "back") await chrome.tabs.goBack(tabId);
      else await chrome.tabs.update(tabId, { url: step.url });
      await waitLoad(tabId, 8000);
      await settle(tabId, 3000, 100);
      return "";
    }
    case "wait": {
      if (!step.text) {
        await sleep(Math.min(step.duration_ms || 80, 10000));
        return "";
      }
      const limit = step.duration_ms > 80 ? step.duration_ms : 5000;
      const t0 = performance.now();
      while (performance.now() - t0 < limit) {
        try {
          const r = await run(tabId, pageStep, [{ op: "text", text: step.text }, ""]);
          if (r && r.has) return "";
        } catch {}
        await sleep(50);
      }
      return `"${step.text}" did not appear within ${limit} ms`;
    }
  }
  const isFill = step.op === "fill" || step.op === "type";
  const isKey = step.op === "key" || step.op === "press";
  const point = step.op === "click" || isFill || step.op === "hover" || step.op === "select" || step.op === "clear" || (step.op === "scroll" && sel);
  const typing = isFill || step.op === "clear";
  let at = null;
  if (point) {
    at = await runSafe(tabId, pageCursor, [sel, step.x ?? 0.5, step.y ?? 0.5, msg.tint || "", msg.who || "", step.op === "click", typing]);
    if (at && at.missing) return `@${String(step.ref).replace(/^@/, "")} is not on the page any more; read the page again`;
  }
  if (trusted && (step.op === "click" || isFill || isKey || step.op === "hover")) {
    await attach(tabId);
    if (step.op === "click") {
      await cdpClick(tabId, at.x, at.y, step);
    } else if (step.op === "hover") {
      await cdp(tabId, "Input.dispatchMouseEvent", { type: "mouseMoved", x: at.x, y: at.y });
    } else if (isFill) {
      const mRaw = String(step.mode || "").trim().toLowerCase();
      const mode = (mRaw === "replace" || mRaw === "overwrite") ? "replace"
        : (mRaw === "insert" || mRaw === "caret" || mRaw === "cursor") ? "insert"
        : (mRaw === "start" || mRaw === "prepend" || mRaw === "beginning") ? "start"
        : (mRaw === "end" || mRaw === "append") ? "end"
        : (step.op === "type" ? "insert" : "replace");
      const prep = await run(tabId, (s, md, txt) => {
        const e = s ? document.querySelector(s) : document.activeElement;
        if (!e) return { err: s ? "missing" : "nothing is focused" };
        if (e.tagName === "SELECT") {
          e.focus({ preventScroll: true });
          const o = [...e.options].find((o) => o.value === txt || o.text.trim() === txt);
          if (!o) return { err: "no-option" };
          e.value = o.value;
          e.dispatchEvent(new Event("input", { bubbles: true }));
          e.dispatchEvent(new Event("change", { bubbles: true }));
          return { select: true };
        }
        if (md === "replace") {
          e.focus({ preventScroll: true });
          if (e.select) e.select();
          else document.execCommand("selectAll");
          return {};
        }
        if (e.tagName === "INPUT" || e.tagName === "TEXTAREA") {
          if (document.activeElement !== e) e.focus({ preventScroll: true });
          const n = e.value.length;
          if (md === "start") { try { e.setSelectionRange(0, 0); } catch {} }
          else if (md === "end") { try { e.setSelectionRange(n, n); } catch {} }
        } else if (e.isContentEditable) {
          const inside = document.activeElement === e || (document.activeElement && e.contains(document.activeElement));
          if (!inside) e.focus({ preventScroll: true });
          const sl = window.getSelection();
          if (sl && !(md === "insert" && sl.rangeCount > 0 && sl.anchorNode && e.contains(sl.anchorNode))) {
            const r = document.createRange();
            r.selectNodeContents(e);
            r.collapse(md === "start");
            sl.removeAllRanges();
            sl.addRange(r);
          }
        }
        return {};
      }, [sel, mode, step.text || ""]);
      if (prep && prep.err === "missing") return `@${String(step.ref).replace(/^@/, "")} is not on the page any more; read the page again`;
      if (prep && prep.err === "no-option") return `no option "${step.text}"`;
      if (prep && prep.err) return prep.err;
      if (!prep || !prep.select) {
        if (step.text) await cdp(tabId, "Input.insertText", { text: step.text });
        else if (mode === "replace") await cdpKey(tabId, "Backspace", 0);
      }
      if (step.submit) await cdpKey(tabId, "Enter", 0);
    } else if (isKey) {
      const kname = String(step.key || "Enter");
      const kmods = step.mods || 0;
      const isPaste = kname.toLowerCase() === "v" && ((kmods & 8) || (kmods & 2)) && !(kmods & 4);
      if (isPaste && (step.clipboard || step.clipboard_html)) {
        const plainOnly = !!(kmods & 1);
        const res = await run(tabId, (clipText, clipHtml, plain) => {
          const t = document.activeElement || document.body;
          const html = plain ? "" : (clipHtml || "");
          let prevented = false;
          try {
            const dt = new DataTransfer();
            if (clipText) dt.setData("text/plain", clipText);
            if (html) dt.setData("text/html", html);
            prevented = !t.dispatchEvent(new ClipboardEvent("paste", { bubbles: true, cancelable: true, composed: true, clipboardData: dt }));
          } catch {}
          if (prevented) return { done: true };
          if (t && t.isContentEditable && html && document.execCommand("insertHTML", false, html)) {
            return { done: true };
          }
          return { done: false };
        }, [step.clipboard || "", step.clipboard_html || "", plainOnly]);
        if ((!res || !res.done) && step.clipboard) {
          await cdp(tabId, "Input.insertText", { text: step.clipboard });
        }
      } else {
        await cdpKey(tabId, kname, kmods);
      }
    }
    return "";
  }
  let r;
  try {
    const s = Object.assign({}, step);
    if (step.op === "click" && !sel && at) {
      s.x = at.x;
      s.y = at.y;
    }
    r = await run(tabId, pageStep, [s, sel]);
  } catch {
    return ""; // the step started a navigation; settle() waits for it
  }
  if (r && r.err === "missing") return `@${String(step.ref).replace(/^@/, "")} is not on the page any more; read the page again`;
  if (r && r.err === "no-option") return `no option "${step.text}"`;
  if (r && r.err) return r.err;
  return "";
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
    return { tab: tab.id, text: await snapshotOf(tab.id) };
  },

  async snapshot(msg) {
    const tab = await usableTab(msg);
    if (tab.status !== "complete") await waitLoad(tab.id, 5000);
    return { tab: tab.id, text: await snapshotOf(tab.id) };
  },

  async act(msg) {
    const tab = await usableTab(msg);
    const t0 = performance.now();
    let executed = 0;
    let error = "";
    const unwatch = await watchTab(tab.id);
    try {
      for (const step of msg.steps || []) {
        const trusted = msg.via === "cdp" || !!step.trusted;
        error = await doStep(tab, msg, step, trusted);
        if (error) break;
        executed++;
        if (step.op === "click" || (step.op === "key" && /^(enter|return)$/i.test(step.key || "")) || step.submit) {
          await settle(tab.id, 1500, 35);
        }
      }
      await settle(tab.id, 5000, 45);
    } finally {
      await unwatch();
      await detach(tab.id);
    }
    return { tab: tab.id, executed, error, ms: Math.round(performance.now() - t0), text: await snapshotOf(tab.id) };
  },

  async screenshot(msg) {
    const tab = await usableTab(msg);
    try {
      await attach(tab.id);
      const m = await cdp(tab.id, "Page.getLayoutMetrics");
      const vw = m.cssVisualViewport.clientWidth;
      const vh = m.cssVisualViewport.clientHeight;
      const scale = Math.min(1, 800 / Math.max(vw, 1));
      const shot = await timed(tab.id, "shot", () => withTimeout(
        cdp(tab.id, "Page.captureScreenshot", { format: "jpeg", quality: 60, clip: { x: 0, y: 0, width: vw, height: vh, scale } }),
        3000,
        null,
      ));
      if (!shot) throw fail("no_screenshot", "the browser did not draw this background tab; read its text instead");
      return { tab: tab.id, data: shot.data, w: Math.round(vw * scale), h: Math.round(vh * scale) };
    } finally {
      await detach(tab.id);
    }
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

  async close(msg) {
    const s = await state();
    const tabId = Number(msg.tab);
    if (!owns(s, msg.lane, tabId)) throw fail("not_agent_tab", "only tabs the agent opened can be closed");
    await chrome.tabs.remove(tabId);
    return {};
  },
};

async function handle(msg) {
  inflight++;
  const t0 = performance.now();
  const tabOf = (res) => Number((res && res.tab) || msg.tab || 0);
  // Milliseconds only: the trace in Diri splits the round trip with these.
  const took = (tabId) => {
    const x = timing.get(tabId) || { load: 0, script: 0, shot: 0 };
    timing.delete(tabId);
    const r = (v) => Math.round(v * 10) / 10;
    return { ext: r(performance.now() - t0), load: r(x.load), script: r(x.script), shot: r(x.shot) };
  };
  try {
    const fn = OPS[msg.op];
    if (!fn) throw fail("bad_op", "unknown command");
    if (msg.op !== "status" && !msg.lane) throw fail("bad_lane", "missing lane");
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

chrome.tabs.onRemoved.addListener(async (tabId) => {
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
  });
  sendHello(p);
}

chrome.runtime.onStartup.addListener(connect);
chrome.runtime.onInstalled.addListener(connect);
connect();
