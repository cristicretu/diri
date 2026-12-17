// Diri: checkboxes, radios and switches the page draws itself, where the real input is hidden or
// the label is only text next to the box. Loaded once per document into the extension's own world
// (background.js, run), and built into diri-cua for its headless browser (src/agent_browser.odin).
globalThis.__diriTG = (() => {
  const BOX = 'input[type=checkbox],input[type=radio]';
  const ANY = BOX + ',[role=checkbox],[role=radio],[role=switch],[aria-checked]';
  const txt = (e) => ((e.nodeType === 3 ? e.data : (e.innerText === undefined ? e.textContent : e.innerText)) || '').replace(/\s+/g, ' ').trim();
  const vis = (e) => e.checkVisibility ? e.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true }) : e.getClientRects().length > 0;
  const up = (e) => e.parentElement || e.getRootNode().host || null;
  const fit = (t) => t.length <= 200 ? t : '';
  // The label a person reads, for a box that does not name itself.
  const near = (e) => {
    const root = e.getRootNode();
    const by = (e.getAttribute('aria-labelledby') || '').split(/\s+/).map((id) => id && root.getElementById ? root.getElementById(id) : null);
    const named = by.map((b) => b ? txt(b) || (b.textContent || '').trim() : '').filter(Boolean).join(' ');
    if (named) return fit(named);
    for (const l of e.labels || []) { const t = txt(l); if (t) return fit(t); }
    for (let n = e.nextSibling; n; n = n.nextSibling) {
      if (n.nodeType !== 1 && n.nodeType !== 3) continue;
      if (n.nodeType === 1 && (n.matches(ANY) || n.querySelector(ANY))) break;
      const t = n.nodeType === 1 && !vis(n) ? '' : txt(n);
      if (t) return fit(t);
    }
    for (let p = up(e), i = 0; p && i < 3; p = up(p), i++) {
      if (/^(BODY|FORM|TABLE|TBODY|UL|OL)$/.test(p.tagName) || p.querySelectorAll(ANY).length > 1) break;
      const t = txt(p);
      if (t) return fit(t);
    }
    return '';
  };
  // What is on screen for a hidden input: its label, or the row around it.
  const stand = (i) => {
    if (vis(i)) return null;
    const ls = [...(i.labels || [])].filter(vis);
    if (ls.length) return ls.find(txt) || ls[0];
    const sized = i.getBoundingClientRect().width >= 8;
    for (let p = up(i), k = 0; p && k < 2; p = up(p), k++) {
      if (/^(BODY|FORM|TABLE|TBODY|UL|OL)$/.test(p.tagName) || !vis(p) || p.closest('a[href],button,[role]') || p.querySelectorAll(ANY).length > 1) return null;
      const r = p.getBoundingClientRect();
      if (r.width >= 8 && r.height >= 8 && (sized || getComputedStyle(p).cursor === 'pointer')) return p;
    }
    return null;
  };
  // The hidden input an element on screen stands for.
  const box = (e) => {
    const c = e.tagName === 'LABEL' ? e.control : (e.childElementCount ? e.querySelector(BOX) : null);
    return c && c.matches(BOX) && stand(c) === e ? c : null;
  };
  // Where to click: not on a link inside the label.
  const spot = (e) => {
    const r = e.getBoundingClientRect(), dx = Math.min(10, r.width / 4), dy = Math.min(10, r.height / 4);
    for (const [x, y] of [[r.width / 2, r.height / 2], [dx, r.height / 2], [r.width - dx, r.height / 2], [dx, dy]]) {
      const hit = e.getRootNode().elementFromPoint(r.left + x, r.top + y);
      const inner = hit && hit.closest('a[href],button,select,textarea');
      if (hit && !(inner && inner !== e && e.contains(inner))) return { x, y };
    }
    return { x: dx, y: r.height / 2 };
  };
  return { BOX, ANY, near, stand, box, spot };
})();
