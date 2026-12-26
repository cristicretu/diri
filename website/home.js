// The home page: one page, split into panes. The words, links and pictures are in index.html; this arranges them.
// A pane opens, the others make room, and the one ribbon on the page goes to it and becomes its picture. The wall is two screens tall; the ribbon follows you down to the last pane.
const clamp = (x, a = 0, b = 1) => Math.max(a, Math.min(b, x)), mix = (a, b, k) => a + (b - a) * k, seg = (t, a, b) => clamp((t - a) / (b - a)), smooth = k => k * k * (3 - 2 * k);
const show = (e, o) => { e.style.opacity = o; e.style.visibility = o > .003 ? 'visible' : 'hidden'; }, put = (e, x, y, s = 1) => { e.style.transform = `translate3d(${x}px,${y}px,0) scale(${s})`; };
const NAMES = ['Claude Code', 'Codex', 'Gemini', 'Cursor', 'Copilot', 'OpenCode', 'Grok'], N = 7, M = 150;
const still = matchMedia('(prefers-reduced-motion: reduce)').matches;

const EMBER = ['#ffb36b', '#ff8f5a', '#f2613d', '#e5455a', '#d93a6a', '#b0549a', '#8a78d8'].map(h => [1, 3, 5].map(i => parseInt(h.slice(i, i + 2), 16))), all = c => Array(N).fill(c);
// From docs/bench.md, "On screen": what each takes on an M4 Max and its 120 Hz screen, in milliseconds.
const BARS = [['Diri opens', 80, [0, 1]], ['A chat opens', 32, [2, 3]], ['A key is on screen', 25, [4, 5]], ['A frame while scrolling', 8.3, [6]]];

const LOGOS = document.querySelectorAll('.marks svg');
const INK = [10, 10, 10], PALE = [222, 143, 78], DAYS = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];
const CARDS = [
  { beam: 255, dark: 0, col: EMBER, tags: NAMES.map(n => n) }, // Every agent, fast.
  { crop: [.196, .07, .80, .93], ratio: 1.6, col: EMBER }, // One step, one page.
  { beam: 0, dark: 1, col: all([10, 10, 10]), tags: BARS.map(b => `${b[0]} <b>${b[1]} ms</b>`) }, // Opens in 80 ms.
  { beam: 10, dark: 1, col: EMBER, tags: NAMES.map((n, i) => LOGOS[i].outerHTML + n) }, // Bring your own agents.
  { beam: 0, dark: 1, crop: [0, .07, 1, .86], ratio: 880 / 1200, col: EMBER }, // Answer the line.
  { col: all([255, 255, 255]), phone: 1 }, // Walk away.
  { left: 1, crop: [0, .3, .92, .7], ratio: 1.6, col: EMBER, beam: 255, size: .056 }, // Agents start agents.
  { col: DAYS.map((_, i) => i < 5 ? INK : PALE), tags: [...DAYS, '9:00'], beam: 255, dark: 1, size: .058, extra: 1, view: [.326, .343, .566, .133] }, // Every weekday at 9.
  { crop: [.595, .1, .4, .87], ratio: 1.6, col: all([255, 255, 255]), tags: ['main', 'faster-export', 'address-book'], beam: 10, dark: 1, size: .062 }, // Keep work apart.
  { zoom: .218, crop: [.65, .07, .325, .84], ratio: 1.6, col: all(INK), beam: 0, size: .062 }, // It uses your Mac.
  { col: EMBER, beam: 10, dark: 1 }, // Free and open source.
].map((c, i) => { // Each entry is a section of index.html, in the same order.
  const e = document.querySelectorAll('.pane')[i], q = s => e.querySelector(s), media = !c.phone && !c.extra && q('.film > *'), more = q('.more'), v = q('video');
  if (still && v) v.poster = v.poster.replace('.webp', '-still.webp');
  const t = (c.tags || []).map(html => { const tag = document.createElement('div'); tag.className = 'tag'; tag.innerHTML = html; more.append(tag); return tag; });
  return { ...c, i, e, t, bg: e.style.background, hit: q('.open'), faceEl: q('.face'), more, head: q('h1, h2'), p: q('p'), fit: q('.fit'), small: q('.small'), film: q('.film'), v, media, note: q('.note'), marks: i === 3 && [...e.querySelectorAll('.face svg')], follow: i === 0 || i === 8, n: 0, x: 0, y: 0, w: 0, h: 0, vx: 0, vy: 0, vw: 0, vh: 0, o: 0, up: 0 }; });
// The button and the links move about the page with the pane that is speaking, so they leave their sections.
const get = document.querySelector('.get'), installCmd = document.querySelector('#install-cmd'), legal = document.querySelector('.legal'), ends = document.querySelector('.ends');
CARDS[10].t = [...ends.children].map(a => { const tag = document.createElement('div'); tag.className = 'tag out'; tag.append(a); return tag; }); ends.remove();
// The one thing on a pane that can't be moved or clipped is a gradient, so it lies on a sheet of its own.
const sky = CARDS[5].sky = document.createElement('div'); sky.className = 'sky'; sky.style.background = CARDS[5].bg; CARDS[5].e.style.background = 'none'; CARDS[5].e.prepend(sky);
const [shade, ring] = ['shade', 'ring'].map(name => { const e = document.createElement('div'); e.className = name; document.body.append(e); return e; }); let ringed = null;
for (const m of CARDS[3].marks) { const { width, height } = m.viewBox.baseVal; m.ratio = width / height; }
for (const c of CARDS) if (c.note) c.note.style.color = c.dark ? '#0a0a0a' : '#fff';
document.body.append(get, ...(installCmd ? [installCmd] : []), legal, ...CARDS.map(c => c.note).filter(Boolean), ...CARDS[10].t);
CARDS.forEach(c => { if (c.fit) { c.fw = c.fit.offsetWidth; c.fh = c.fit.offsetHeight; } });

const canvas = document.createElement('canvas'), g = canvas.getContext('2d'); canvas.setAttribute('aria-hidden', 'true'); document.body.append(canvas);
let W, H, K, D, tight, G = 10, open = -1, order = CARDS.map((_, i) => i), sc = 0, was = 0, fling = 0, home = 0, glide = -1, mx = -1e4, my = 0, press = null, held = null, next = 0, auto = !still, now = 0, last = 0;

// Where the panes are at rest, two screens of them, and around an open one.
const TOPS = [[0, 0, .56, .64], [.56, 0, .44, .64], [0, .64, .34, .36], [.34, .64, .2, .36], [.54, .64, .22, .36], [.76, .64, .24, .36]], ENDS = [[0, 0, .58, .5], [.58, 0, .42, .5], [0, .5, .26, .5], [.26, .5, .24, .5], [.5, .5, .5, .5]];
const TALL = [[0, 0, 1, .42], [0, .42, 1, .24], [0, .66, .55, .16], [.55, .66, .45, .16], [0, .82, .45, .18], [.45, .82, .55, .18]], TEND = [[0, 0, 1, .25], [0, .25, .5, .17], [.5, .25, .5, .17], [0, .42, 1, .25], [0, .67, 1, .33]];
const peek = () => tight ? .965 : .93; // the first screen stops a little short, so the next one shows
const slots = () => { const a = tight ? TALL : TOPS, b = tight ? TEND : ENDS, p = peek(); return [...a.map(([x, y, w, h]) => [x, y * p, w, h * p]), ...b.map(([x, y, w, h]) => [x, p + y, w, h])]; };
const far = () => peek() * (H - G);
const px = r => [G + r[0] * (W - G), G + r[1] * (H - G), r[2] * (W - G) - G, r[3] * (H - G) - G];
const wall = i => { const r = px(slots()[order.indexOf(i)]); r[1] -= sc; return r; }, CUT = () => tight ? .83 : .845;
const place = c => { if (open < 0) return wall(c.i); const cut = CUT(); if (c.i === open) return px([0, 0, 1, cut]); const k = order.filter(i => i !== open).indexOf(c.i), h = (1 - cut) / (tight ? 2 : 1); return tight ? px([k % 5 / 5, cut + (k > 4 ? h : 0), .2, h]) : px([k / 10, cut, .1, h]); };

// ---- The ribbon. Seven strands of 151 points; every picture is the same strands somewhere else.
const path = document.createElementNS('http://www.w3.org/2000/svg', 'path'); path.setAttribute('d', 'M 640 -700 C 640 -300, 638 20, 640 220 C 642 420, 648 600, 632 690 C 612 790, 520 806, 458 792 C 356 770, 326 676, 342 598 C 360 512, 452 470, 532 492 C 630 520, 700 640, 812 720 C 900 782, 1010 790, 1150 760 C 1400 704, 1700 560, 2300 560');
const LEN = path.getTotalLength(), A0 = .17, A1 = .93, P = Array.from({ length: M + 1 }, (_, i) => { const a = path.getPointAtLength(mix(A0, A1, i / M) * LEN); return [a.x, a.y]; }), NR = P.map((p, i) => { const a = P[Math.max(0, i - 1)], b = P[Math.min(M, i + 1)], l = Math.hypot(b[0] - a[0], b[1] - a[1]) || 1; return [-(b[1] - a[1]) / l, (b[0] - a[0]) / l]; });
const round = (x, y, w, h, r, f) => { // a point along a rounded rectangle, from the middle of its foot and round
  r = Math.min(r, w / 2, h / 2); const a = w - 2 * r, b = h - 2 * r, q = Math.PI * r / 2, L = 2 * (a + b) + 4 * q; let d = f * L; const S = [[a / 2, k => [x + w / 2 - k, y + h]], [q, k => [x + r - Math.sin(k / r) * r, y + h - r + Math.cos(k / r) * r]], [b, k => [x, y + h - r - k]], [q, k => [x + r - Math.cos(k / r) * r, y + r - Math.sin(k / r) * r]], [a, k => [x + r + k, y]], [q, k => [x + w - r + Math.sin(k / r) * r, y + r - Math.cos(k / r) * r]], [b, k => [x + w, y + r + k]], [q, k => [x + w - r + Math.cos(k / r) * r, y + h - r + Math.sin(k / r) * r]], [a / 2, k => [x + w - r - k, y + h]]]; for (const [l, at] of S) { if (d <= l) return at(d); d -= l; } return [x + w / 2, y + h]; };
// Where things sit in an open pane: beside the words, or in a tall window under the button, in whatever is left there.
const headZ = w => Math.min(w * .135, 64), low = () => 22 + headZ(W - 2 * G) * 1.84 + 14 + 17 * 2.56 + 22 + 48 + 24;
const room = c => { if (tight) return tall(c); const pad = Math.max(30, c.w * .03); if (c.i === 5) { const h = c.h * .86, w = h / (906 / 434); return { pad, x: c.x + c.w * .7 - w / 2, y: c.y + c.h * .07, w, h }; }
  if (c.i === 1) { const w = Math.min(c.w * .62, (c.h - pad * 2 - 84) * 1.6), h = w / 1.6; return { pad, x: c.x + c.w - pad - w, y: c.y + (c.h - h - 70) / 2, w, h }; }
  if (c.i === 4) { const h = c.h - pad * 2, w = h * c.ratio; return { pad, x: c.x + c.w * .72 - w / 2, y: c.y + pad, w, h }; }
  if (c.i === 6) { const w = Math.min(c.w * .53, (c.h - 130) * 1.6), h = w / 1.6; return { pad, x: c.x + c.w - w - c.w * .055, y: c.y + (c.h - h) / 2, w, h }; }
  if (c.i === 7) { const w = c.w * .52, h = w * (c.view[3] / 1.6 / c.view[2]); return { pad, x: c.x + c.w - w - c.w * .045, y: c.y + c.h * .09, w, h }; }
  if (c.i === 8) { const w = Math.min(c.w * .5, Math.min(c.h * .62, c.h * .734 - 40 - pad) * 1.6), h = w / 1.6; return { pad, x: c.x + c.w - w - c.w * .04, y: c.y + pad, w, h }; }
  if (c.i === 9) { const q = 1.6 * (1 - c.zoom), w = Math.min(c.w * .56, (c.h - 130) * q), h = w / q; return { pad, x: c.x + c.w - w - c.w * .045, y: c.y + pad, w, h }; }
  return { pad }; };
// What the strands need above and below each picture, and its shape.
const tall = c => { const pad = 22, [up, down, q] = { 1: [0, 76, 1.6], 4: [0, 22, c.ratio], 5: [30, 16, 434 / 906], 6: [28, 46, 1.6], 8: [0, 132, 1.6], 9: [0, c.h * .07 + 38, 1.6 * (1 - (c.zoom || 0))] }[c.i] || [0, 0, 0];
  if (c.i === 7) { const w = c.w - 2 * pad; return { pad, x: c.x + pad, y: c.y + low(), w, h: w * (c.view[3] / 1.6 / c.view[2]) }; } if (!q) return { pad };
  const left = Math.max(60, c.h - low() - up - down), side = c.i === 4 ? 46 : 0, w = Math.min(c.w - 2 * pad - side, left * q), h = w / q; return { pad, x: c.x + (c.w - w + side) / 2, y: c.y + low() + up + (left - h) * .4, w, h }; };
// Where the agent's pointer is in the recording, as parts of its window: the buttons it presses, and when.
const HITS = [[.9, 352, 724], [2, 205, 668], [3.1, 300, 496], [4.2, 352, 724], [5.3, 352, 724], [6.4, 352, 724], [7.6, 440, 716]].map(([t, x, y]) => [t, ((722 + x * .659) / 1100 - .218) / .782, (97 + y * .659) / 688]);
const spotAt = t => { let a = HITS[0]; for (const b of HITS) { if (t < b[0]) { const k = smooth(clamp((t - b[0] + .7) / .7)); return [mix(a[1], b[1], k), mix(a[2], b[2], k)]; } a = b; } return [a[1], a[2]]; };
const dayY = (c, n) => { const r = room(c), a = r.y + r.h + c.h * (tight ? .095 : .17), b = c.y + c.h - (tight ? 24 : c.h * .09); return mix(a, b, n / 6); }, dayX = c => room(c).x + (tight ? 92 : c.w * .11);
const rowY = (c, n) => c.y + (tight ? low() + 12 + n * Math.min(c.h * .085, (c.h - low() - 44) / 6) : c.h * (.5 + (n - 3) * .118)), rowX = c => c.x + c.w * (tight ? .4 : .6), barY = (c, r) => c.y + (tight ? low() + 34 + r * Math.min(c.h * .15, (c.h - low() - 64) / 3) : c.h * (.24 + r * .2)), barX = c => c.x + (tight ? 22 : c.w * .42);
// The first and last panes: big words, the button, and the d beside them, or under them where a pane is narrow.
const HEAD = .36, hero = c => { const pad = Math.min(c.w, c.h) * .065 + 7, wide = c.w > c.h * 1.12, extra = c.i === 0 && installCmd ? (tight ? 30 : 34) : 0, z = wide ? Math.min((c.w * .53 - pad) / c.fw, (c.h - pad * 2 - 72 - extra) / c.fh) : Math.min((c.w * .66 - pad) / c.fw, c.h * HEAD / c.fh); return { pad, wide, z, spot: [pad + 1, wide ? c.h - 49 - pad - extra : pad + 15 + c.h * HEAD] }; };
const SPAN = [], dee = (c, n, t) => {
  const a = c.o, q0 = hero(c), under = q0.spot[1] + 48 + (c.i === 0 && installCmd ? 42 : 12), s0 = q0.wide ? Math.min(c.h / 760, c.w / 1240) : Math.min((c.h - under - 14) / 470, c.w / 820), s1 = tight ? Math.min(c.w / 800, (c.top - 42) / 464) : Math.min(c.h / 800, c.w / 1560), s = mix(s0, s1, a);
  const x0 = q0.wide ? c.w * .75 : Math.max(c.w * .52, Math.max(q0.pad + c.fw * q0.z, q0.spot[0] + GETW) + 18 - 92 * s0), y0 = q0.wide ? c.h * .47 : (under + c.h - 14) / 2, cx = c.x + mix(x0, c.w * (tight ? .4 : .59), a), cy = c.y + mix(y0, tight ? Math.min(c.h * .36, c.top - 12 - 232 * s1) : c.h * .5, a);
  const j = Math.min(M - 1, Math.floor(t)), q = t - j, at = (A, k) => mix(A[j][k], A[j + 1][k], q), F = mix(A0, A1, t / M), o = n - 3, k = smooth(clamp((F - .6) / .3)), loop = Math.sin(clamp((F - .24) / .34) * Math.PI), off = o * 78 * s / N * (1 + loop * (.5 + .06 * Math.sin(now * .6 + n * 1.7))) + o * k * c.h * mix(.035, tight ? .05 : .11, a) + k * Math.sin(F * 9 + now * .5 + n * 2.1) * 6;
  // The stem always reaches the top of the pane: where it is too short, its straight part is stretched.
  const foot = cy - 420 * s, head = cy + (P[0][1] - 640) * s, up = c.y - 12; let y = cy + (at(P, 1) - 640) * s + at(NR, 1) * off; if (head > up && y < foot) y = foot - (foot - y) * (foot - up) / (foot - head);
  return [cx + (at(P, 0) - 500) * s + at(NR, 0) * off, y, 78 * s / N * .64]; };
const FIG = [
  (c, n, f, i) => { // the d of the icon, with its tail opening up; each strand runs from the pane's top to its right edge
    if (!i) { const lim = c.x + c.w - c.o * (tight ? 0 : c.i === 10 ? 190 : 160); let a = 0, z = M; while (a < 40 && dee(c, n, a + 1)[1] < c.y) a++; for (let t = 90; t <= M; t++) if (dee(c, n, t)[0] >= lim) { const u = dee(c, n, t - 1)[0], v = dee(c, n, t)[0]; z = t - 1 + clamp((lim - u) / (v - u || 1)); break; } SPAN[n] = [a, z, dee(c, 3, z)[1]]; }
    const S = SPAN[n], p = dee(c, n, mix(S[0], S[1], f)); if (!tight) p[1] = mix(p[1], S[2] + (n - 3) * c.h * .066, smooth(seg(f, .68, 1)) * c.o); return p; },
  (c, n, f) => { const r = room(c), q = 9 + n * 9, ins = 12 + n * 13, w = r.w - ins * 2, up = 10, R = 12, half = w / 2 - R, L = 2 * (half + R * 1.2 + up), d = (f - .5) * L, s = Math.sign(d) || 1, m = Math.abs(d), y = r.y + r.h + q; let x, z; if (m < half) { x = m; z = 0; } else if (m < half + R * 1.2) { const b = (m - half) / (R * 1.2) * Math.PI / 2; x = half + Math.sin(b) * R; z = -(1 - Math.cos(b)) * R; } else { x = half + R; z = -R - Math.min(up, m - half - R * 1.2); } return [r.x + r.w / 2 + s * x, y + Math.max(z, -9), 2.6]; },
  (c, n, f) => { const r = BARS.findIndex(b => b[2].includes(n)), b = BARS[r], x0 = barX(c), full = c.x + c.w - (tight ? 22 : c.w * .045) - x0, h = tight ? 9 : c.h * .034, y = barY(c, r) + (b[2].indexOf(n) - (b[2].length - 1) / 2) * h * .98; return [x0 + f * full * b[1] / 80, y, b[2].length < 2 ? h * 2 : h + .6, 1]; },
  (c, n, f) => { const x0 = c.x, y0 = c.y + c.h * (tight ? .93 : .86) + (n - 3) * 11, x1 = rowX(c) - 22, y1 = rowY(c, n), k = smooth(seg(f, tight ? .12 : clamp((c.w * .03 + GETW + 20 + c.links[0]) / (x1 - x0) - .12, .3, .55), 1)), m = Math.sin(f * 7 + now * .9 + n) * 5 * Math.sin(f * Math.PI); return [mix(x0, x1, f), mix(y0, y1, k) + m, tight ? 4 : 6.2]; },
  (c, n, f) => { const r = room(c), gap = tight ? 6 : 13, x = r.x - (tight ? 12 : 30) - n * gap, sway = Math.sin(f * 5 + now * 1.1 - n * .5) * (tight ? 1.5 : 4); return [x + sway, r.y + r.h * mix(.02, .98, f), tight ? 3 : 6]; },
  (c, n, f) => { const r = room(c), q = (tight ? 6 : 16) + n * (tight ? 5 : 17) + Math.sin(now * 1.4 - n * .55) * (tight ? 2 : 5); return [...round(r.x - q, r.y - q, r.w + 2 * q, r.h + 2 * q, r.w * .18 + q, f), mix(5, 1.4, n / 6)]; },
  (c, n, f) => { // one line comes in, seven go round the window, one comes out
    const r = room(c), up = n < 3, q = up ? 12 + (2 - n) * (tight ? 7 : 13) : 12 + (n - 3) * (tight ? 7 : 13), y0 = tight ? r.y + r.h / 2 : c.y + c.h * .8, y1 = r.y + r.h / 2, yy = up ? r.y - q : r.y + r.h + q, x0 = c.x - 4, x1 = c.x + c.w + 4, x = mix(x0, x1, f);
    const a = tight ? r.x : r.x - 8, b = r.x + r.w, a0 = tight ? a - 24 : Math.max(a - c.w * .16, c.x + r.pad + GETW + 40 + c.links[0]), inn = smooth(clamp((x - a0) / (a - a0 - (tight ? 2 : c.w * .01)))), out = smooth(clamp((x - b - 2) / (x1 - b - 8))), w = Math.sin(f * 9 + now * 1.2 + n) * (tight ? 1 : 1.5); return [x, mix(mix(y0 + (n - 3) * 1.2, yy + w, inn), y1 + (n - 3) * 1.2, out), tight ? 2.6 : 4.6]; },
  (c, n, f) => { // a line a day, with a loop at nine on the days it runs
    const x0 = dayX(c), x1 = c.x + c.w - (tight ? 22 : c.w * .045), y = dayY(c, n), gap = dayY(c, 1) - dayY(c, 0), R = gap * .37, a = 9 / 24, s = Math.min(tight ? .075 : .05, 1.4 * R / (x1 - x0)), k = clamp((f - .3) / .4); f = f < .3 ? f / .3 * (a - s) : f < .7 ? a - s + 2 * s * k : mix(a + s, 1, (f - .7) / .3); if (n > 4) return [mix(x0, x1, f), y, tight ? 2.6 : 4]; const g0 = k * 2 * Math.PI, push = Math.sin(now * 1.3 - n * .6) * .06; return [mix(x0, x1, f) + Math.sin(g0) * R * 1.25, y - (1 - Math.cos(g0)) * R * (1 + push), tight ? 2.6 : 4]; },
  (c, n, f) => { // main, and the copies that leave it and come back
    const r = room(c), m = tight ? r.y + r.h + 64 : c.y + c.h * .83, gap = tight ? 11 : c.h * .032, x = mix(c.x - 4, c.x + c.w + 4, f); if (!n) return [x, m, tight ? 5 : 8]; const up = n % 2, lane = Math.ceil(n / 2) * (up ? -1 : 1), L = .06 + n * .055 + (tight ? .1 : 0), Z = .97 - ((n * 3) % 7) * .05, t = tight ? .09 : .06, k = smooth(clamp((f - L) / t)) * (1 - smooth(clamp((f - Z + t) / t))); return [x, m + lane * gap * k, tight ? 2.4 : 3.6]; },
  (c, n, f) => { // the pointer, and where it has been
    const r = room(c), t = c.v ? c.v.currentTime : 0, p = spotAt(t), q = spotAt(t - .06 * n - .12), tx = r.x + p[0] * r.w, ty = r.y + p[1] * r.h, bx = r.x + q[0] * r.w, o = n - 3, y0 = c.y + c.h * (tight ? .93 : .942) + o * (tight ? 6 : 9), x0 = c.x - 4, g0 = 1 - f, X1 = c.x + c.w * (tight ? .6 : .62), X2 = bx + r.w * .1 + o * 14, Y2 = c.y + c.h * (tight ? .99 : 1.04) + o * 8;
    const B = (a, b, d, e) => g0 ** 3 * a + 3 * g0 * g0 * f * b + 3 * g0 * f * f * d + f ** 3 * e; return [B(x0, X1, X2, tx + 5), B(y0, y0, Y2, ty + 12), tight ? 2.6 : 4.4]; },
];
FIG.push(FIG[0]);
let from = 0, to = 0, go = 1; // the ribbon is on its way from one picture to another
const pts = Array.from({ length: N }, () => new Float32Array((M + 1) * 2)), wid = new Float32Array(N), rgb = Array.from({ length: N }, () => [0, 0, 0]), START = []; // where it was when it set off
const ribbon = dt => {
  go = still ? 1 : Math.min(1, go + dt / .95); const b = CARDS[to], near = Math.min(120, b.w * .14) ** 2;
  for (let n = 0; n < N; n++) { let w = 0; for (let i = 0; i <= M; i++) { const f = i / M, B = FIG[to](b, n, f, i); let x = B[0], y = B[1]; w += B[2]; if (go < 1) { const k = smooth(clamp(go * 1.55 - f * .42 - n * .022)), S = START[n]; x = mix(S[i * 2], x, k); y = mix(S[i * 2 + 1], y, k); }
      const dx = x - mx, dy = y - my, r = (dx * dx + dy * dy) / near; if (to !== 2 && r < 1) { const q = (1 - r) ** 2 * .5; x += dx * q; y += dy * q; } pts[n][i * 2] = x; pts[n][i * 2 + 1] = y; }
    const k = smooth(go); wid[n] = go < 1 ? mix(START.w[n], w / (M + 1), k) : w / (M + 1); if (go < 1 && wid[n] > 6) wid[n] = mix(wid[n], 6, Math.sin(go * Math.PI) ** .5); for (let j = 0; j < 3; j++) rgb[n][j] = go < 1 ? mix(START.c[n][j], b.col[n][j], k) : b.col[n][j]; }
  g.setTransform(D * K, 0, 0, D * K, 0, 0); g.clearRect(0, 0, W, H); g.lineJoin = 'round';
  for (const c of CARDS) if (c.media && c.o > .02) { const r = room(c), k = smooth(c.o); g.strokeStyle = c.i === 4 || c.i > 6 ? `rgb(0 0 0 / ${.1 * k})` : `rgb(255 255 255 / ${.12 * k})`; g.lineWidth = 1; g.beginPath(); g.roundRect(mix(c.x - 1, r.x, k) - .5, mix(c.y - 1, r.y, k) - .5, mix(c.w + 2, r.w, k) + 1, mix(c.h + 2, r.h, k) + 1, 12 * k + .5); g.stroke(); }
  const line = (n, a, z) => { g.beginPath(); for (let i = a; i <= z; i++) g.lineTo(pts[n][i * 2], pts[n][i * 2 + 1]); g.stroke(); }, cut = go >= 1 || from === to;
  g.save(); if (cut) { g.beginPath(); g.roundRect(b.x, b.y, b.w, b.h, 16); g.clip(); } g.lineCap = to === 2 && go > .9 ? 'butt' : 'round';
  for (let n = 0; n < N; n++) { g.strokeStyle = `rgb(${rgb[n].map(Math.round)})`; g.lineWidth = wid[n]; line(n, 0, M); const beat = go >= 1 && b.beam && (to !== 7 || n < 5) ? 1 : 0; b.beat = mix(b.beat || 0, beat, .02); if (b.beat > .02 && beat) { const a = Math.floor((now * .1 + n * .37) % 1.15 * M), z = Math.min(M, a + 13); if (a < M) { g.strokeStyle = `rgba(${b.beam},${b.beam},${b.beam},${b.beat})`; line(n, a, z); } } }
  if (to === 9 && go > .8) { const x = pts[3][M * 2], y = pts[3][M * 2 + 1], z = (tight ? 1.1 : 1.9) * smooth(seg(go, .8, 1)); g.translate(x - 5 * z, y - 10 * z); g.scale(z, z); g.beginPath(); for (const [a, b] of [[0, 0], [0, 17], [4, 13.2], [6.8, 19.6], [9.6, 18.4], [6.9, 12.2], [12.4, 12.2]]) g.lineTo(a, b); g.closePath(); g.lineJoin = 'round'; g.lineWidth = 2.4; g.strokeStyle = '#fff'; g.stroke(); g.fillStyle = '#0a0a0a'; g.fill(); } g.restore(); };
const send = i => { for (let n = 0; n < N; n++) START[n] = pts[n].slice(); START.w = wid.slice(); START.c = rgb.map(c => c.slice()); from = to; to = i; go = 0; };

const SEQ = [-1, 0, 6, 3, 1, 2, 4, 7, 8, 9, 5, 10];
const show_ = (i, top) => { if (i === open) return; const old = open; if (i < 0) { const [, y, , h] = px(slots()[order.indexOf(old)]); sc = was = clamp(y + h / 2 - H / 2, 0, far()); if (old === 0 || top) sc = was = 0; home = sc > far() * .5 ? 10 : 0; } fling = 0; glide = -1; open = i; send(i < 0 ? home : i); CARDS.forEach((c, n) => { c.hit.setAttribute('aria-expanded', n === i); if (n === i && c.v && !still) c.v.currentTime = [0, 3.6, 0, 0, .2, 0, .2, .4, 0, 0][n] || 0; }); next = now + 9; };
const seen = i => { const c = CARDS[i], y = c.y + c.h / 2; return y > 0 && y < H; };
const step = d => { if (open < 0 && d > 0) return show_(SEQ.slice(1).find(seen) ?? 0); show_(SEQ[(SEQ.indexOf(open) + d + SEQ.length) % SEQ.length]); };
const roll = d => { sc = clamp(sc + d, 0, far()); glide = -1; };

// ---- Hands: press opens, dragging moves, scrolling goes through them one by one.
const mark = () => { auto = false; }; // the first press, scroll or key ends the tour for good
const under = (x, y) => CARDS.filter(c => x > c.x && x < c.x + c.w && y > c.y && y < c.y + c.h).sort((a, b) => b.up - a.up)[0];
addEventListener('pointerdown', e => { if (e.button || e.target.closest?.('a, #install-cmd')) return; mark(); const x = e.clientX / K, y = e.clientY / K, c = under(x, y); fling = 0; if (c) press = { c, ly: y, x, y, gx: (x - c.x) / c.w, gy: (y - c.y) / c.h }; });
addEventListener('pointermove', e => { mx = e.clientX / K; my = e.clientY / K; if (!press) return; mark(); if (e.pointerType === 'touch') { if (open < 0) { roll(press.ly - my); fling = mix(fling, (press.ly - my) * 60, .4); press.moved = press.moved || Math.abs(my - press.y) > 8; } press.ly = my; return; } if (!held && open < 0 && Math.hypot(mx - press.x, my - press.y) > 6) { held = press.c; held.e.classList.add('held'); } if (held) { const S = slots(), a = order.indexOf(held.i), b = S.findIndex(r => { let [x, y, w, h] = px(r); y -= sc; return mx > x && mx < x + w && my > y && my < y + h; }); if (b >= 0 && b !== a) [order[a], order[b]] = [order[b], order[a]]; } });
addEventListener('pointerup', e => { mark(); if (held) { held.e.classList.remove('held'); } else if (press) { const d = press.y - e.clientY / K; if (e.pointerType === 'touch' && open < 0 && press.moved) ; else if (e.pointerType === 'touch' && Math.abs(d) > 40) step(Math.sign(d)); else if (Math.hypot(e.clientX / K - press.x, e.clientY / K - press.y) < 8) show_(press.c.i === open ? -1 : press.c.i); } press = held = null; if (e.pointerType === 'touch') mx = -1e4; });
addEventListener('pointercancel', () => { held?.e.classList.remove('held'); press = held = null; }); document.addEventListener('pointerleave', () => mx = -1e4);
let wheel = 0, quiet = 0; addEventListener('wheel', e => { if (e.ctrlKey) return; e.preventDefault(); mark(); const t = performance.now(); if (t - quiet < 750) { if (open < 0) quiet = Math.max(quiet, t - 650); return; } if (open < 0) { roll(e.deltaY * (e.deltaMode ? 30 : 1)); return; } wheel += e.deltaY + e.deltaX; if (Math.abs(wheel) > 40) { step(Math.sign(wheel)); wheel = 0; quiet = t; } }, { passive: false });
addEventListener('keydown', e => { if (e.metaKey || e.ctrlKey || e.altKey) return; if (['ArrowRight', 'ArrowDown', 'PageDown'].includes(e.key)) step(1); else if (['ArrowLeft', 'ArrowUp', 'PageUp'].includes(e.key)) step(-1); else if (e.key === 'Escape') show_(-1); else return; mark(); });
// Enter, Space and screen readers press the button itself; the pointer is handled above.
for (const c of CARDS) c.hit.addEventListener('click', e => { if (e.detail) return; mark(); show_(c.i === open ? -1 : c.i); });

addEventListener('focusout', () => { ringed = null; show(ring, 0); });
addEventListener('focusin', e => { mark(); const c = CARDS.find(c => c.hit === e.target); if (c && c.hit.matches(':focus-visible')) { ringed = c; show(ring, 1); } if (!c || open >= 0 || (c.y >= 0 && c.y + c.h <= H)) return; const [, y, , h] = px(slots()[order.indexOf(c.i)]); glide = clamp(y + h / 2 - H / 2, 0, far()); });

// ---- Drawing a pane. Nothing here changes a size, so the browser never lays out or repaints while things move:
// a pane and its recording are sheets as big as the window that are moved, scaled and clipped.
const clip = (w, h, r) => `inset(0 ${W - w}px ${H - h}px 0 round ${r}px)`;
const paint = c => {
  const o = c.o, strip = c.h < H * .21; c.e.style.clipPath = clip(c.w, c.h, 16);
  if (!c.media) show(c.faceEl, 1 - seg(o, 0, .45)); show(c.more, seg(o, .5, .95)); if (c.sky) c.sky.style.transform = `scale(${c.w / W},${c.h / H})`;
  if (c.fit) { const pad = Math.min(c.w, c.h) * .065 + 7, foot = c.small && !strip ? 32 : 0, z = (c.i === 0 || c.i === 10) && !strip ? hero(c).z : Math.min((c.w - pad * 2) / c.fw, (c.h - pad * 2 - foot) / c.fh); put(c.fit, pad - 5 * z, pad - 4 * z, z);
    if (c.small) { show(c.small, strip ? 0 : 1); put(c.small, 20, c.h - 36); } if (c.media) { const k = clamp((H * .22 - c.h) / (H * .04)) * (1 - o); show(c.fit, k); show(c.film, 1 - k); } }
  if (c.i === 8 || c.i === 9) { const bg = o < .01 && c.h > H * .2 ? '#fff' : c.bg; if (bg !== c.was) c.e.style.background = c.was = bg; }
  if (c.marks) { const pad = c.w * .07, w = c.w - 2 * pad, h = c.h - 2 * pad, a = w * .15, b = Math.min(a, h * .38), gap = h * .12; c.marks.forEach((m, n) => { const z = Math.min(a / 100, b / (100 / m.ratio)); put(m, c.w / 2 + (n % 4 - 1.5) * w * .24 - 50 * z, c.h / 2 + (n < 4 ? -1 : 1) * (b + gap) / 2 - 50 / m.ratio * z, z); }); }
  if (c.media) { // the recording, filling its pane at rest and whole when it is open
    const [cx, cy, cw, ch] = c.crop, r = room(c), vw = Math.max(c.w / cw, c.h / ch * c.ratio), vh = vw / c.ratio, k = smooth(o), fw = mix(c.w + 2, r.w, k), fh = mix(c.h + 2, r.h, k), iw = mix(vw, r.w / (1 - (c.zoom || 0)), k), ix = mix(-cx * vw - (c.left ? 0 : (vw * cw - c.w) / 2), -(c.zoom || 0) * iw, k), iy = mix(-cy * vh - Math.max(0, vh * ch - c.h) * .3, 0, k);
    put(c.film, mix(-1, r.x - c.x, k), mix(-1, r.y - c.y, k)); c.film.style.clipPath = clip(fw, fh, 12 * k); put(c.media, ix, iy, iw / 1280); }
  if (c.phone) { const r = room(c.full), z = r.w / 434; put(c.film, r.x - c.full.x - 8 * z, r.y - c.full.y - 8 * z + (1 - smooth(o)) * 80); } };
// The words of an open pane, put where they belong in it once for each size of window.
const write = c => {
  const [x, y, w, h] = px([0, 0, 1, CUT()]), f = c.full = { ...c, x, y, w, h, o: 1 }, r = room(f), z = tight ? headZ(w) : Math.min(w * (c.size || (c.i === 3 || c.i === 2 ? .068 : .074)), h * .16), fs = tight ? 17 : Math.max(18, Math.min(24, w * .0165)), deep = z * 1.84 + (tight ? 14 : 22) + fs * 2.56 + 22 + 48, top = c.i === 0 || c.i === 10 ? h - r.pad - deep - (c.i === 0 && installCmd ? 36 : tight && c.i === 10 ? 68 : 0) : c.i === 1 && !tight ? (h - deep) / 2 : r.pad; c.get = [r.pad, top + deep - 48]; c.top = top;
  c.head.style.cssText = `left:${r.pad}px;top:${top}px;font-size:${z}px`; c.p.style.cssText = `left:${r.pad + 2}px;top:${top + z * 1.84 + (tight ? 14 : 22)}px;font-size:${fs}px;width:${tight ? w - 2 * r.pad : Math.min(w * .3, 400)}px`;
  if (c.extra) { const [a, b, u] = c.view, iw = r.w / u; put(c.film, r.x - x, r.y - y); c.film.style.width = r.w + 'px'; c.film.style.height = r.h + 'px'; c.film.style.borderRadius = '14px'; c.v.style.width = iw + 'px'; put(c.v, -a * iw, -b * iw / 1.6); }
  if (c.phone) { c.film.style.width = 450 * r.w / 434 + 'px'; c.film.style.height = 922 * r.w / 434 + 'px'; }
  if (c.i === 10) return;
  c.t.forEach((t, n) => { const size = v => { t.style.fontSize = v + 'px'; };
    if (c.i === 7) { size(tight ? 14 : 19); if (n < 7) put(t, r.x - x, dayY(f, n) - y - (tight ? 9 : 12)); else put(t, mix(dayX(f), x + w - (tight ? 22 : w * .045), 9 / 24) - x - t.offsetWidth / 2, dayY(f, 0) - y - (dayY(f, 1) - dayY(f, 0)) * .74 - (tight ? 24 : 32)); }
    else if (c.i === 8) size(tight ? 13 : 16); else if (c.i === 0) size(17);
    else if (c.i === 2) { size(tight ? 15 : 19); put(t, barX(f) - x, barY(f, n) - y - (tight ? 9 : h * .034) - (tight ? 26 : 36)); }
    else { const z = tight ? 22 : Math.min(h * .075, w * .038); size(z); put(t, rowX(f) - x, rowY(f, n) - y - z * .6); } }); };
// Labels that hold on to a strand.
const follow = c => c.t.forEach((t, n) => {
  if (c.i === 8) { const [at, strand] = (tight ? [[.02, 0], [.55, 5], [.59, 6]] : [[.028, 0], [.5, 5], [.5, 6]])[n], e = pts[strand], j = Math.round(at * M); put(t, e[j * 2] - c.x, e[j * 2 + 1] - c.y - (n === 2 ? -8 : tight ? 22 : 28)); show(t, seg(go, .85, 1)); }
  else { put(t, pts[n][M * 2] - c.x + 12, pts[n][M * 2 + 1] - c.y - 10); show(t, tight ? 0 : seg(go, .85, 1)); } });

const B = { x: 0, y: 0, k: 0 };
const draw = dt => {
  if (open < 0) { if (fling && !press) { sc = clamp(sc + fling * dt, 0, far()); fling *= Math.exp(-dt * 3); if (Math.abs(fling) < 8) fling = 0; } if (glide >= 0) { sc = mix(sc, glide, still ? 1 : 1 - Math.exp(-dt * 6)); if (Math.abs(sc - glide) < .5) glide = -1; }
    const d = sc - was; was = sc; if (d) { for (const c of CARDS) if (c !== held) c.y -= d; B.y -= d; for (const S of START) for (let i = 1; i < S.length; i += 2) S[i] -= d; for (const p of pts) for (let i = 1; i < p.length; i += 2) p[i] -= d; }
    const h = sc > far() * (home ? .42 : .58) ? 10 : 0; if (h !== home) { home = h; send(h); } }
  // At rest one recording plays: the one under the pointer, or else the first in view. The others hold still.
  const reels = open < 0 ? CARDS.filter(c => c.v && !c.extra && c.h >= H * .18 && c.y < H * .8 && c.y + c.h > H * .2) : [], lead = (reels.find(c => mx > c.x && mx < c.x + c.w && my > c.y && my < c.y + c.h) || reels[0])?.i;
  for (const c of CARDS) {
    let [x, y, w, h] = place(c); if (c === held) { x = mx - press.gx * c.w; y = my - press.gy * c.h; } const stiff = c === held ? 900 : 220, damp = c === held ? 56 : 28;
    if (still || !c.w) Object.assign(c, { x, y, w, h }); else for (let s = 0; s < 2; s++) for (const [k, v, t] of [['x', 'vx', x], ['y', 'vy', y], ['w', 'vw', w], ['h', 'vh', h]]) { c[v] += ((t - c[k]) * stiff - c[v] * damp) * dt / 2; c[k] += c[v] * dt / 2; }
    // A pane that has all but arrived has arrived: from then on it costs nothing.
    if (Math.abs(x - c.x) + Math.abs(y - c.y) + Math.abs(w - c.w) + Math.abs(h - c.h) < .05 && Math.abs(c.vx) + Math.abs(c.vy) + Math.abs(c.vw) + Math.abs(c.vh) < 1) Object.assign(c, { x, y, w, h, vx: 0, vy: 0, vw: 0, vh: 0 });
    c.o = c.i === open ? Math.max(c.o, 0) + (1 - c.o) * (1 - Math.exp(-dt * 7)) : c.o * Math.exp(-dt * 9); if (still) c.o = c.i === open ? 1 : 0; if (c.o < .002) c.o = 0; if (c.o > .998) c.o = 1;
    c.up = mix(c.up, c === held ? 1 : 0, 1 - Math.exp(-dt * 14)); if (c.up < .002) c.up = 0;
    if (c.v) { const on = !still && (open < 0 ? c.i === lead : c.i === open); if (on && c.v.paused) c.v.play().catch(() => {}); else if (!on && !c.v.paused) c.v.pause(); }
    if (c.o && c.follow) follow(c);
    const sized = c.w !== c.dw || c.h !== c.dh || c.o !== c.do; if (!sized && c.x === c.dx && c.y === c.dy && c.up === c.dup) continue;
    const st = c.e.style; st.transform = `translate3d(${c.x + c.w * c.up * .015}px,${c.y + c.h * c.up * .015}px,0) scale(${1 - c.up * .03})`; const z = c.i === open ? 5 : c.up > .05 ? 7 : c.o > .05 ? 4 : 1; if (z !== c.z) st.zIndex = c.z = z;
    if (sized) paint(c); Object.assign(c, { dx: c.x, dy: c.y, dw: c.w, dh: c.h, do: c.o, dup: c.up });
  }
  const lit = held || CARDS.find(c => c.up); if (lit) { shade.style.width = lit.w + 'px'; shade.style.height = lit.h + 'px'; put(shade, lit.x, lit.y); } if (lit || shade.on) show(shade, lit ? lit.up : 0); shade.on = lit;
  if (ringed) { ring.style.width = ringed.w + 'px'; ring.style.height = ringed.h + 'px'; put(ring, ringed.x, ringed.y); }
  // The one button: under the words of whichever pane is speaking.
  const c = CARDS[open < 0 ? home : open], spot = open >= 0 ? c.get : hero(c).spot, k = B.k && !still ? 1 - Math.exp(-dt * 13) : 1; B.k = 1; B.x = mix(B.x, c.x + spot[0], k); B.y = mix(B.y, c.y + spot[1], k); put(get, B.x, B.y); get.style.background = c.dark ? '#0a0a0a' : '#fff'; get.style.color = c.dark ? '#fff' : '#0a0a0a';
  // Beside the button, only the links there is room for.
  if (c.note) { const w = open < 0 ? place(c)[2] : c.full.w, left = open < 0 && w <= place(c)[3] * 1.12 ? 0 : w - spot[0] - GETW - 32; let sum = 0, fit = 0; for (const l of c.links) if ((sum += l + 4) < left) fit++; if (fit !== c.fits) { c.fits = fit; [...c.note.children].forEach((a, n) => { a.style.visibility = n < fit ? '' : 'hidden'; }); } }
  for (const d of CARDS) { const on = d === c && (open < 0 || go > .35) && !(open === 10 && !tight); d.n = still ? +on : clamp(d.n + (on ? dt * 5 : -dt * 9)); if (d.note && (d.n || d.shown)) { put(d.note, B.x + GETW + 20, B.y + 4); show(d.note, d.n); } if (d.i === 0 && installCmd && (d.n || d.shown)) { put(installCmd, B.x, B.y + 56); show(installCmd, d.n); } d.shown = d.n; }
  const z = CARDS[10], zo = open === 10 ? seg(go, .8, 1) * seg(z.o, .8, 1) : 0; if (zo || z.out) { let x = z.x + 24; z.t.forEach((t, n) => { if (tight) { const ok = n > 0 && n < 6 && n !== 4; put(t, x - 8, z.y + z.h - 78); show(t, ok ? zo : 0); if (ok) x += t.offsetWidth; } else { put(t, pts[n][M * 2] + 6, pts[n][M * 2 + 1] - 20); show(t, zo); } }); put(legal, tight ? z.x + 14 : B.x + GETW + 20, tight ? z.y + z.h - 42 : B.y + 4); show(legal, zo); } z.out = zo;
  ribbon(dt);
};
let GETW = 0; new ResizeObserver(() => { GETW = get.offsetWidth; }).observe(get);
const size = () => { GETW = get.offsetWidth; tight = innerWidth < innerHeight * .95;
  // Under the smallest size the panes are laid out for, the whole page is drawn at that size and made smaller.
  K = Math.min(1, ...(tight ? [innerWidth / 375, innerHeight / 740] : [innerWidth / 1000, innerHeight / 560])); W = innerWidth / K; H = innerHeight / K; Object.assign(document.body.style, { width: W + 'px', height: H + 'px', transform: K < 1 ? `scale(${K})` : '' }); document.documentElement.classList.toggle('tight', tight); sc = was = clamp(sc, 0, far()); G = tight ? 6 : 10; D = Math.min(2, devicePixelRatio); canvas.width = W * K * D; canvas.height = H * K * D; canvas.style.width = W + 'px'; canvas.style.height = H + 'px'; CARDS.forEach(c => { const [x, y, w, h] = place(c); Object.assign(c, { x, y, w, h, vx: 0, vy: 0, vw: 0, vh: 0, dw: 0 }); for (const e of [c.e, c.media && c.film]) if (e) { e.style.width = W + 'px'; e.style.height = H + 'px'; } write(c); c.links = c.note ? [...c.note.children].map(a => a.offsetWidth) : []; }); B.k = 0; };
addEventListener('resize', size); size(); document.documentElement.classList.add('ready'); next = 7; if (!still) CARDS[1].v.currentTime = 5.5;
// scripts/share.mjs stops the clock and films the page a frame at a time.
window.wall = { CARDS, draw: dt => { now += dt; draw(dt); }, show: show_, stop: () => { auto = false; stopped = true; now = 0; }, get open() { return open; }, get order() { return order; }, get scroll() { return sc; }, far, get home() { return home; } };
let stopped = false; requestAnimationFrame(function tick(t) { const dt = Math.min(.034, (t - last) / 1000 || 0); last = t; now += dt; draw(dt); if (stopped) return; if (auto && now > next && !document.hidden) { if (open === 10) { auto = false; show_(-1, true); } else step(1); } requestAnimationFrame(tick); });
