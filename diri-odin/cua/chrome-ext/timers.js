// Diri: installed in an agent tab's own page world before its scripts run (see background.js,
// "Page timers in background tabs"). Tracks short timers, fetches, and recent console/network errors.
(() => {
  if (window.__diriSkip) return void delete window.__diriSkip;
  if (window.__diriT) return;
  const st = window.setTimeout, ct = window.clearTimeout;
  const T = (window.__diriT = { q: new Map(), f: 0, reqs: new Map(), rid: 0, loaded: 0, long: 0, ws: 0, logs: [], st, ct, act: -1e9, side: new Map(), run: null });
  // Requests that nobody is waiting for: posts the page marks as outliving it (keepalive, how
  // analytics are sent), and the third and later copy of a request it keeps repeating by itself, a
  // poll. One that comes back after more than 5 s is a refresh, and what it brings is worth the wait.
  // Within 2 s of input either may be the answer to that input, so they count as any other; only
  // a poll that follows straight on from the copy before it is still a poll.
  for (const n of ['pointerdown', 'click', 'keydown', 'input', 'submit', 'paste', 'drop', 'wheel', 'scroll']) {
    addEventListener(n, () => { T.act = performance.now(); }, { capture: true, passive: true });
  }
  const repeats = new Map();
  const side = (rid, method, url, body, keepalive) => {
    const now = performance.now();
    if (keepalive && now - T.act >= 2000 && !/^get$/i.test(method)) return void T.side.set(rid, 'sent');
    if (body && typeof body !== 'string') return;
    // The time in the address is all that tells some polls apart.
    const key = `${method} ${String(url).replace(/([?&][^=&]*=)\d{10,13}(?=&|$)/g, '$1')} ${body || ''}`.slice(0, 2000);
    const seen = repeats.get(key) || { n: 0, last: now, ended: -1e9 };
    if (now - Math.max(seen.last, seen.ended) > 5000) seen.n = 0;
    seen.last = now;
    polls.set(rid, seen);
    if (now - T.act < 2000 && (seen.n < 3 || now - seen.ended > 50)) return;
    if (!seen.n && repeats.size >= 200) repeats.clear();
    repeats.set(key, seen);
    if (++seen.n > 2) T.side.set(rid, 'poll');
  };
  const polls = new Map(); // request -> its entry in repeats
  const asides = new WeakMap(); // answers to the requests above
  let bodies = 0;
  const over = (rid) => {
    if (polls.has(rid)) { polls.get(rid).ended = performance.now(); polls.delete(rid); }
    T.reqs.delete(rid);
    T.side.delete(rid);
    T.f = Math.max(0, T.f - 1);
  };
  const push = (kind, msg) => {
    const s = String(msg || '').replace(/\s+/g, ' ').trim().slice(0, 240);
    if (!s) return;
    T.logs.push({ kind, msg: s, ms: Math.round(performance.now()) });
    if (T.logs.length > 30) T.logs.shift();
  };
  const fmtArgs = (args) => {
    const out = [];
    for (let i = 0; i < args.length; i++) {
      const a = args[i];
      if (a instanceof Error) out.push(a.message || String(a));
      else if (typeof a === 'object' && a !== null) { try { out.push(JSON.stringify(a).slice(0, 120)); } catch { out.push(String(a)); } }
      else out.push(String(a));
    }
    return out.join(' ');
  };
  const ce = console.error, cw = console.warn;
  if (typeof ce === 'function') console.error = function (...a) { push('error', fmtArgs(a)); return ce.apply(this, a); };
  if (typeof cw === 'function') console.warn = function (...a) { push('warn', fmtArgs(a)); return cw.apply(this, a); };
  addEventListener('error', (ev) => {
    push('error', (ev && ev.message) || 'uncaught error');
  });
  addEventListener('unhandledrejection', (ev) => {
    const r = ev && ev.reason;
    push('error', 'unhandledrejection: ' + (r && r.message ? r.message : String(r || 'unknown')));
  });
  window.setTimeout = function (fn, ms, ...a) {
    const d = +ms || 0;
    if (typeof fn !== 'function' || d > 1500) { T.long++; return st.call(window, fn, ms, ...a); }
    const now = performance.now();
    // own: started by the last input, or by a timer that was. A loop the page keeps going is not.
    const t = { fn, a, due: now + d, own: now - T.act < 500 && (!T.run || T.run.own), fire: (win) => {
      const outer = T.run;
      T.run = t;
      try { fn.apply(win, a); } finally { T.run = outer; }
    } };
    const id = st.call(window, function () { if (T.q.delete(id)) t.fire(this); }, ms);
    T.q.set(id, t);
    return id;
  };
  window.clearTimeout = function (id) { T.q.delete(id); return ct.call(window, id); };
  const of = window.fetch;
  if (of) window.fetch = function (input, init) {
    const rid = ++T.rid;
    T.reqs.set(rid, performance.now());
    T.f++;
    const method = (init && init.method) || (input && input.method) || 'GET';
    const rawUrl = typeof input === 'string' ? input : (input && input.url) || '';
    const asked = typeof input === 'object' && input && input.body !== undefined ? input : null; // a Request
    side(rid, method, rawUrl || String(input), (init && init.body) || (asked && asked.body), (init && init.keepalive) || (asked && asked.keepalive));
    const shortUrl = rawUrl.split('?')[0].slice(0, 120);
    const p = of.apply(this, arguments);
    p.then(
      (res) => { if (res && T.side.has(rid)) asides.set(res, T.side.get(rid)); over(rid); if (res && !res.ok) push('net', `${method.toUpperCase()} ${shortUrl} -> ${res.status}`); },
      (err) => { over(rid); push('net', `${method.toUpperCase()} ${shortUrl} -> ${(err && err.message) || 'failed'}`); },
    );
    return p;
  };
  // fetch() is done at the headers. The body can come later, and the page shows nothing until it has
  // read it, so a read under way counts as a request too. A page that never reads it waits for nothing.
  for (const n of ['json', 'text', 'arrayBuffer', 'blob', 'formData', 'bytes']) {
    const read = Response.prototype[n];
    if (!read) continue;
    Response.prototype[n] = function () {
      const p = read.apply(this, arguments);
      const id = `body${++bodies}`;
      T.reqs.set(id, performance.now());
      T.f++;
      if (asides.has(this)) T.side.set(id, asides.get(this));
      const end = () => over(id);
      p.then(end, end);
      return p;
    };
  }
  const oo = XMLHttpRequest.prototype.open;
  const os = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.open = function (m, u) { this.__diriM = m; this.__diriR = String(u || ''); this.__diriU = this.__diriR.split('?')[0].slice(0, 120); return oo.apply(this, arguments); };
  XMLHttpRequest.prototype.send = function (body) {
    const rid = ++T.rid;
    side(rid, this.__diriM, this.__diriR, body, false);
    T.reqs.set(rid, performance.now());
    T.f++;
    this.addEventListener('loadend', () => {
      over(rid);
      if (this.status >= 400 || this.status === 0) push('net', `${String(this.__diriM || 'GET').toUpperCase()} ${this.__diriU || ''} -> ${this.status || 'failed'}`);
    }, { once: true });
    return os.apply(this, arguments);
  };
  // Counted only, so a click whose whole effect is a socket message is not taken for a dead one.
  const ws = window.WebSocket && WebSocket.prototype.send;
  if (ws) WebSocket.prototype.send = function () { T.ws++; return ws.apply(this, arguments); };
  if (document.readyState === 'complete') T.loaded = performance.now();
  else addEventListener('load', () => { T.loaded = performance.now(); });
})();
