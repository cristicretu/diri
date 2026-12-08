// Diri: installed in an agent tab's own page world before its scripts run (see background.js,
// "Page timers in background tabs"). Tracks short timers and fetches; changes no behaviour.
(() => {
  if (window.__diriT) return;
  const st = window.setTimeout, ct = window.clearTimeout;
  const T = (window.__diriT = { q: new Map(), f: 0, loaded: 0, st, ct });
  window.setTimeout = function (fn, ms, ...a) {
    const d = +ms || 0;
    if (typeof fn !== 'function' || d > 1500) return st.call(window, fn, ms, ...a);
    const id = st.call(window, function () { if (T.q.delete(id)) fn.apply(this, a); }, ms);
    T.q.set(id, { fn, a, due: performance.now() + d });
    return id;
  };
  window.clearTimeout = function (id) { T.q.delete(id); return ct.call(window, id); };
  const of = window.fetch;
  if (of) window.fetch = function () { T.f++; const p = of.apply(this, arguments); p.then(() => T.f--, () => T.f--); return p; };
  const os = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.send = function () { T.f++; this.addEventListener('loadend', () => T.f--, { once: true }); return os.apply(this, arguments); };
  if (document.readyState === 'complete') T.loaded = performance.now();
  else addEventListener('load', () => { T.loaded = performance.now(); });
})();
