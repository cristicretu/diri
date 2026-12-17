// Diri: installed in an agent tab's own page world before its scripts run (see background.js,
// "Page timers in background tabs"). Tracks short timers, fetches, and recent console/network errors.
(() => {
  if (window.__diriSkip) return void delete window.__diriSkip;
  if (window.__diriT) return;
  const st = window.setTimeout, ct = window.clearTimeout;
  const T = (window.__diriT = { q: new Map(), f: 0, reqs: new Map(), rid: 0, loaded: 0, long: 0, ws: 0, logs: [], st, ct });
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
    const id = st.call(window, function () { if (T.q.delete(id)) fn.apply(this, a); }, ms);
    T.q.set(id, { fn, a, due: performance.now() + d });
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
    const shortUrl = rawUrl.split('?')[0].slice(0, 120);
    const p = of.apply(this, arguments);
    p.then(
      (res) => { T.reqs.delete(rid); T.f = Math.max(0, T.f - 1); if (res && !res.ok) push('net', `${method.toUpperCase()} ${shortUrl} -> ${res.status}`); },
      (err) => { T.reqs.delete(rid); T.f = Math.max(0, T.f - 1); push('net', `${method.toUpperCase()} ${shortUrl} -> ${(err && err.message) || 'failed'}`); },
    );
    return p;
  };
  const oo = XMLHttpRequest.prototype.open;
  const os = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.open = function (m, u) { this.__diriM = m; this.__diriU = String(u || '').split('?')[0].slice(0, 120); return oo.apply(this, arguments); };
  XMLHttpRequest.prototype.send = function () {
    const rid = ++T.rid;
    T.reqs.set(rid, performance.now());
    T.f++;
    this.addEventListener('loadend', () => {
      T.reqs.delete(rid);
      T.f = Math.max(0, T.f - 1);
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
