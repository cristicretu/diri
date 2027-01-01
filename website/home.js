// The home page: one page, split into panes. The words, links and pictures are in index.html; this arranges them.
// A pane opens, the others make room, and the one ribbon on the page goes to it and becomes its picture. The wall is two screens tall; the ribbon follows you down to the last pane.
const clamp = (x, a = 0, b = 1) => Math.max(a, Math.min(b, x)), mix = (a, b, k) => a + (b - a) * k, seg = (t, a, b) => clamp((t - a) / (b - a)), smooth = k => k * k * (3 - 2 * k);
const show = (e, o) => { if (o !== e._o) e.style.opacity = e._o = o; const v = o > .003 ? 'visible' : 'hidden'; if (v !== e._v) e.style.visibility = e._v = v; };
const put = (e, x, y, s = 1) => { e.style.transform = s === 1 ? `translate3d(${x}px,${y}px,0)` : `translate3d(${x}px,${y}px,0) scale(${s})`; };
const NAMES = ['Claude Code', 'Codex', 'Gemini', 'Grok Build', 'Copilot', 'OpenCode', 'Pi'], N = 7, M = 150;
const still = matchMedia('(prefers-reduced-motion: reduce)').matches;

const EMBER = ['#ffb36b', '#ff8f5a', '#f2613d', '#e5455a', '#d93a6a', '#b0549a', '#8a78d8'].map(h => [1, 3, 5].map(i => parseInt(h.slice(i, i + 2), 16))), all = c => Array(N).fill(c);
// From docs/bench.md, "On screen": what each takes on an M4 Max and its 120 Hz screen, in milliseconds.
const BARS = [['Diri opens', 80, [0, 1]], ['A chat opens', 32, [2, 3]], ['A key is on screen', 25, [4, 5]], ['A frame while scrolling', 8.3, [6]]];

const PANES = document.querySelectorAll('.pane'), LOGOS = document.querySelectorAll('.marks svg');
const INK = [10, 10, 10], PALE = [222, 143, 78], DAYS = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];
const CARDS = [
  { beam: 255, dark: 0, col: EMBER, tags: NAMES }, // Every agent, fast.
  { crop: [.196, .07, .80, .93], ratio: 1.6, col: EMBER }, // One step, one page.
  { beam: 0, dark: 1, col: all([10, 10, 10]), tags: BARS.map(b => `${b[0]} <b>${b[1]} ms</b>`), htmlTags: 1 }, // Opens in 80 ms.
  { beam: 10, dark: 1, col: EMBER, tags: NAMES, logoTags: 1 }, // Bring your own agents.
  { beam: 0, dark: 1, crop: [0, .07, 1, .86], ratio: 880 / 1200, col: EMBER }, // Answer the line.
  { col: all([255, 255, 255]), phone: 1 }, // Walk away.
  { left: 1, crop: [0, .3, .92, .7], ratio: 1.6, col: EMBER, beam: 255, size: .056 }, // Agents start agents.
  { col: DAYS.map((_, i) => i < 5 ? INK : PALE), tags: [...DAYS, '9:00'], beam: 255, dark: 1, size: .058, extra: 1, view: [.326, .343, .566, .133] }, // Every weekday at 9.
  { crop: [.595, .1, .4, .87], ratio: 1.6, col: all([255, 255, 255]), tags: ['main', 'faster-export', 'address-book'], beam: 10, dark: 1, size: .062 }, // Keep work apart.
  { zoom: .218, crop: [.65, .07, .325, .84], ratio: 1.6, col: all(INK), beam: 0, size: .062 }, // It uses your Mac.
  { col: EMBER, beam: 10, dark: 1 }, // Free and open source.
].map((c, i) => { // Each entry is a section of index.html, in the same order.
  const e = PANES[i], q = s => e.querySelector(s), media = !c.phone && !c.extra && q('.film > *'), more = q('.more'), v = q('video');
  more._o = 0; more._v = 'hidden';
  if (still && v && v.poster) v.poster = v.poster.replace('.webp', '-still.webp');
  return { ...c, i, e, t: null, colStr: c.col.map(([r, g, b]) => `rgb(${r},${g},${b})`), beamPre: c.beam ? `rgba(${c.beam},${c.beam},${c.beam},` : '', beamFull: c.beam ? `rgb(${c.beam},${c.beam},${c.beam})` : '', bg: e.style.background, hit: q('.open'), faceEl: q('.face'), more, head: q('h1, h2'), p: q('p'), fit: q('.fit'), small: q('.small'), film: q('.film'), v, media, note: q('.note'), marks: i === 3 && [...e.querySelectorAll('.face svg')], follow: i === 0 || i === 8, n: 0, dn: -1, nbx: -1e9, nby: -1e9, ngw: -1, fits: -1, writtenGen: 0, fk: -1, smVis: -1, x: 0, y: 0, w: 0, h: 0, vx: 0, vy: 0, vw: 0, vh: 0, o: 0, up: 0, dx: 1e9, dy: 1e9, dw: 0, dh: 0, do: -1, dup: -1 }; });
const MEDIA_CARDS = CARDS.filter(c => c.media), VIDEO_CARDS = CARDS.filter(c => c.v && !c.extra);
// The button and the links move about the page with the pane that is speaking, so they leave their sections.
const get = document.querySelector('.get'), installCmd = document.querySelector('#install-cmd'), legal = document.querySelector('.legal'), ends = document.querySelector('.ends');
CARDS[10].t = [...ends.children].map(a => { const tag = document.createElement('div'); tag.className = 'tag out'; tag.append(a); return tag; }); ends.remove();
// The one thing on a pane that can't be moved or clipped is a gradient, so it lies on a sheet of its own.
const sky = CARDS[5].sky = document.createElement('div'); sky.className = 'sky'; sky.style.background = CARDS[5].bg; CARDS[5].e.style.background = 'none'; CARDS[5].e.prepend(sky);
const shade = document.createElement('div'), ring = document.createElement('div'); shade.className = 'shade'; ring.className = 'ring'; let ringed = null;
for (const m of CARDS[3].marks) { const { width, height } = m.viewBox.baseVal; m.ratio = width / height; }
for (const c of CARDS) if (c.note) c.note.style.color = c.dark ? '#0a0a0a' : '#fff';
const canvas = document.createElement('canvas'), g = canvas.getContext('2d'); canvas.setAttribute('aria-hidden', 'true');
document.body.append(shade, ring, get, ...(installCmd ? [installCmd] : []), legal, ...CARDS.map(c => c.note).filter(Boolean), ...CARDS[10].t, canvas);
let W, H, K, D, tight, G = 10, open = -1, order = CARDS.map((_, i) => i), sc = 0, was = 0, fling = 0, home = 0, glide = -1, mx = -1e4, my = 0, press = null, held = null, next = 0, auto = !still, now = 0, last = 0;

// Where the panes are at rest, two screens of them, and around an open one.
const TOPS = [[0, 0, .56, .64], [.56, 0, .44, .64], [0, .64, .34, .36], [.34, .64, .2, .36], [.54, .64, .22, .36], [.76, .64, .24, .36]], ENDS = [[0, 0, .58, .5], [.58, 0, .42, .5], [0, .5, .26, .5], [.26, .5, .24, .5], [.5, .5, .5, .5]];
const TALL = [[0, 0, 1, .42], [0, .42, 1, .24], [0, .66, .55, .16], [.55, .66, .45, .16], [0, .82, .45, .18], [.45, .82, .55, .18]], TEND = [[0, 0, 1, .25], [0, .25, .5, .17], [.5, .25, .5, .17], [0, .42, 1, .25], [0, .67, 1, .33]];
const peek = () => tight ? .965 : .93; // the first screen stops a little short, so the next one shows
const far = () => peek() * (H - G), CUT = () => tight ? .83 : .845;
// Cached pixel rectangles for all 11 wall slots, the open slot, and the 10 strip slots (rebuilt only on resize).
const SX = new Float32Array(11), SY = new Float32Array(11), SW = new Float32Array(11), SH = new Float32Array(11);
const STRIP_X = new Float32Array(10), STRIP_Y = new Float32Array(10), STRIP_W = new Float32Array(10), STRIP_H = new Float32Array(10);
const slotOf = new Int8Array(11), stripIdx = new Int8Array(11);
let OPEN_X = 0, OPEN_Y = 0, OPEN_W = 0, OPEN_H = 0, _px = 0, _py = 0, _pw = 0, _ph = 0;
const syncOrder = () => {
  for (let s = 0, k = 0; s < 11; s++) {
    const id = order[s]; slotOf[id] = s;
    if (open >= 0 && id !== open) stripIdx[id] = k++;
  }
};
syncOrder();
const cacheSlots = () => {
  const a = tight ? TALL : TOPS, b = tight ? TEND : ENDS, p = peek(), wg = W - G, hg = H - G;
  for (let i = 0; i < 6; i++) { const r = a[i]; SX[i] = G + r[0] * wg; SY[i] = G + r[1] * p * hg; SW[i] = r[2] * wg - G; SH[i] = r[3] * p * hg - G; }
  for (let i = 0; i < 5; i++) { const r = b[i]; SX[6 + i] = G + r[0] * wg; SY[6 + i] = G + (p + r[1]) * hg; SW[6 + i] = r[2] * wg - G; SH[6 + i] = r[3] * hg - G; }
  const cut = CUT(), sh = (1 - cut) / (tight ? 2 : 1);
  OPEN_X = G; OPEN_Y = G; OPEN_W = wg - G; OPEN_H = cut * hg - G;
  for (let k = 0; k < 10; k++) {
    const rx = tight ? (k % 5) / 5 : k / 10, ry = tight ? cut + (k > 4 ? sh : 0) : cut, rw = tight ? .2 : .1;
    STRIP_X[k] = G + rx * wg; STRIP_Y[k] = G + ry * hg; STRIP_W[k] = rw * wg - G; STRIP_H[k] = sh * hg - G;
  }
};
const placeTo = c => {
  if (open < 0) { const s = slotOf[c.i]; _px = SX[s]; _py = SY[s] - sc; _pw = SW[s]; _ph = SH[s]; return; }
  if (c.i === open) { _px = OPEN_X; _py = OPEN_Y; _pw = OPEN_W; _ph = OPEN_H; return; }
  const k = stripIdx[c.i]; _px = STRIP_X[k]; _py = STRIP_Y[k]; _pw = STRIP_W[k]; _ph = STRIP_H[k];
};

// ---- The ribbon. Seven strands of 151 points; every picture is the same strands somewhere else.
// Sample the 8 cubic Bezier segments by arc length in pure JS (matches SVG getPointAtLength to < 0.025 px without SVG DOM).
const A0 = .17, A1 = .93, PX = new Float32Array(M + 1), PY = new Float32Array(M + 1), NRX = new Float32Array(M + 1), NRY = new Float32Array(M + 1);
(() => {
  const segs = [[640,-700,640,-300,638,20,640,220],[640,220,642,420,648,600,632,690],[632,690,612,790,520,806,458,792],[458,792,356,770,326,676,342,598],[342,598,360,512,452,470,532,492],[532,492,630,520,700,640,812,720],[812,720,900,782,1010,790,1150,760],[1150,760,1400,704,1700,560,2300,560]];
  const S = 64, tot = segs.length * S, sx = new Float64Array(tot + 1), sy = new Float64Array(tot + 1), sl = new Float64Array(tot + 1);
  sx[0] = 640; sy[0] = -700; let idx = 0, acc = 0;
  for (let k = 0; k < segs.length; k++) {
    const [x0, y0, x1, y1, x2, y2, x3, y3] = segs[k];
    for (let s = 1; s <= S; s++) {
      const t = s / S, u = 1 - t, u2 = u * u, t2 = t * t;
      const x = u2 * u * x0 + 3 * u2 * t * x1 + 3 * u * t2 * x2 + t2 * t * x3;
      const y = u2 * u * y0 + 3 * u2 * t * y1 + 3 * u * t2 * y2 + t2 * t * y3;
      acc += Math.hypot(x - sx[idx], y - sy[idx]); idx++; sx[idx] = x; sy[idx] = y; sl[idx] = acc;
    }
  }
  for (let i = 0, j = 0; i <= M; i++) {
    const target = mix(A0, A1, i / M) * acc;
    while (j < tot - 1 && sl[j + 1] < target) j++;
    const k = (target - sl[j]) / (sl[j + 1] - sl[j] || 1);
    PX[i] = sx[j] + (sx[j + 1] - sx[j]) * k; PY[i] = sy[j] + (sy[j + 1] - sy[j]) * k;
  }
  for (let i = 0; i <= M; i++) {
    const a = i > 0 ? i - 1 : 0, b = i < M ? i + 1 : M, dx = PX[b] - PX[a], dy = PY[b] - PY[a], l = Math.hypot(dx, dy) || 1;
    NRX[i] = -dy / l; NRY[i] = dx / l;
  }
})();
// Where things sit in an open pane: beside the words, or in a tall window under the button, in whatever is left there.
const headZ = w => Math.min(w * .135, 64), low = () => 22 + headZ(W - 2 * G) * 1.84 + 14 + 17 * 2.56 + 22 + 48 + 24;
const _R = { pad: 0, x: 0, y: 0, w: 0, h: 0 }, _H = { pad: 0, wide: false, z: 0, sx: 0, sy: 0 };
const tallInto = (c, out) => {
  const pad = 22, ci = c.i; out.pad = pad;
  if (ci === 7) { const w = c.w - 44; out.x = c.x + pad; out.y = c.y + low(); out.w = w; out.h = w * (c.view[3] / 1.6 / c.view[2]); return out; }
  let up = 0, down = 0, q = 0;
  if (ci === 1) { down = 76; q = 1.6; }
  else if (ci === 4) { down = 22; q = c.ratio; }
  else if (ci === 5) { up = 30; down = 16; q = 434 / 906; }
  else if (ci === 6) { up = 28; down = 46; q = 1.6; }
  else if (ci === 8) { down = 132; q = 1.6; }
  else if (ci === 9) { down = c.h * .07 + 38; q = 1.6 * (1 - (c.zoom || 0)); }
  else return out;
  const lo = low(), left = Math.max(60, c.h - lo - up - down), side = ci === 4 ? 46 : 0, w = Math.min(c.w - 44 - side, left * q), h = w / q;
  out.x = c.x + (c.w - w + side) / 2; out.y = c.y + lo + up + (left - h) * .4; out.w = w; out.h = h; return out;
};
const room = (c, out = _R) => {
  if (tight) return tallInto(c, out);
  const pad = Math.max(30, c.w * .03), ci = c.i; out.pad = pad;
  if (ci === 5) { const h = c.h * .86, w = h / (906 / 434); out.x = c.x + c.w * .7 - w / 2; out.y = c.y + c.h * .07; out.w = w; out.h = h; return out; }
  if (ci === 1) { const w = Math.min(c.w * .62, (c.h - pad * 2 - 84) * 1.6), h = w / 1.6; out.x = c.x + c.w - pad - w; out.y = c.y + (c.h - h - 70) / 2; out.w = w; out.h = h; return out; }
  if (ci === 4) { const h = c.h - pad * 2, w = h * c.ratio; out.x = c.x + c.w * .72 - w / 2; out.y = c.y + pad; out.w = w; out.h = h; return out; }
  if (ci === 6) { const w = Math.min(c.w * .53, (c.h - 130) * 1.6), h = w / 1.6; out.x = c.x + c.w - w - c.w * .055; out.y = c.y + (c.h - h) / 2; out.w = w; out.h = h; return out; }
  if (ci === 7) { const w = c.w * .52, h = w * (c.view[3] / 1.6 / c.view[2]); out.x = c.x + c.w - w - c.w * .045; out.y = c.y + c.h * .09; out.w = w; out.h = h; return out; }
  if (ci === 8) { const w = Math.min(c.w * .5, Math.min(c.h * .62, c.h * .734 - 40 - pad) * 1.6), h = w / 1.6; out.x = c.x + c.w - w - c.w * .04; out.y = c.y + pad; out.w = w; out.h = h; return out; }
  if (ci === 9) { const q = 1.6 * (1 - c.zoom), w = Math.min(c.w * .56, (c.h - 130) * q), h = w / q; out.x = c.x + c.w - w - c.w * .045; out.y = c.y + pad; out.w = w; out.h = h; return out; }
  return out;
};
// Where the agent's pointer is in the recording, as parts of its window: the buttons it presses, and when.
const HITS = [[.9, 352, 724], [2, 205, 668], [3.1, 300, 496], [4.2, 352, 724], [5.3, 352, 724], [6.4, 352, 724], [7.6, 440, 716]].map(([t, x, y]) => [t, ((722 + x * .659) / 1100 - .218) / .782, (97 + y * .659) / 688]);
let _sx = 0, _sy = 0;
const spotAt = t => { let a = HITS[0]; for (let i = 0; i < HITS.length; i++) { const b = HITS[i]; if (t < b[0]) { const k = smooth(clamp((t - b[0] + .7) / .7)); _sx = mix(a[1], b[1], k); _sy = mix(a[2], b[2], k); return; } a = b; } _sx = a[1]; _sy = a[2]; };
const dayY = (c, n, r = room(c)) => { const a = r.y + r.h + c.h * (tight ? .095 : .17), b = c.y + c.h - (tight ? 24 : c.h * .09); return mix(a, b, n / 6); }, dayX = (c, r = room(c)) => r.x + (tight ? 92 : c.w * .11);
const rowY = (c, n) => c.y + (tight ? low() + 12 + n * Math.min(c.h * .085, (c.h - low() - 44) / 6) : c.h * (.5 + (n - 3) * .118)), rowX = c => c.x + c.w * (tight ? .4 : .6), barY = (c, r) => c.y + (tight ? low() + 34 + r * Math.min(c.h * .15, (c.h - low() - 64) / 3) : c.h * (.24 + r * .2)), barX = c => c.x + (tight ? 22 : c.w * .42);
// The first and last panes: big words, the button, and the d beside them, or under them where a pane is narrow.
const HEAD = .36, hero = (c, out = _H) => {
  const pad = Math.min(c.w, c.h) * .065 + 7, wide = c.w > c.h * 1.12, extra = c.i === 0 && installCmd ? (tight ? 30 : 34) : 0;
  out.pad = pad; out.wide = wide;
  out.z = wide ? Math.min((c.w * .53 - pad) / c.fw, (c.h - pad * 2 - 72 - extra) / c.fh) : Math.min((c.w * .66 - pad) / c.fw, c.h * HEAD / c.fh);
  out.sx = pad + 1; out.sy = wide ? c.h - 49 - pad - extra : pad + 15 + c.h * HEAD; return out;
};
// Hoisted frame-level state for FIG[0] / FIG[10] (the d ribbon) and zero-allocation strand generators.
let dS = 0, dCx = 0, dCy = 0, dFoot = 0, dStretch = 0, dBaseW = 0, dTailSpread = 0, dLim = 0, dW = 0, _dx = 0, _dy = 0;
const PREV_A = new Int16Array(N), PREV_Z = new Int16Array(N);
const BAR_ROW = [0, 0, 1, 1, 2, 2, 3], BAR_OFF = [-.5, .5, -.5, .5, -.5, .5, 0], BAR_LEN = [80, 80, 32, 32, 25, 25, 8.3], BAR_SINGLE = [0, 0, 0, 0, 0, 0, 1];
const CURSOR_PTS = [0, 0, 0, 17, 4, 13.2, 6.8, 19.6, 9.6, 18.4, 6.9, 12.2, 12.4, 12.2];
const prepDee = c => {
  const a = c.o, h0 = hero(c, _H), under = h0.sy + 48 + (c.i === 0 && installCmd ? 42 : 12);
  const s0 = h0.wide ? Math.min(c.h / 760, c.w / 1240) : Math.min((c.h - under - 14) / 470, c.w / 820);
  const s1 = tight ? Math.min(c.w / 800, (c.top - 42) / 464) : Math.min(c.h / 800, c.w / 1560);
  dS = mix(s0, s1, a);
  const x0 = h0.wide ? c.w * .75 : Math.max(c.w * .52, Math.max(h0.pad + c.fw * h0.z, h0.sx + GETW) + 18 - 92 * s0);
  const y0 = h0.wide ? c.h * .47 : (under + c.h - 14) / 2;
  dCx = c.x + mix(x0, c.w * (tight ? .4 : .59), a);
  dCy = c.y + mix(y0, tight ? Math.min(c.h * .36, c.top - 12 - 232 * s1) : c.h * .5, a);
  dFoot = dCy - 420 * dS;
  const head = dCy + (PY[0] - 640) * dS, up = c.y - 12;
  dStretch = head > up ? (dFoot - up) / (dFoot - head) : 0;
  dBaseW = 78 * dS / N; dW = dBaseW * .64;
  dTailSpread = c.h * mix(.035, tight ? .05 : .11, a);
  dLim = c.x + c.w - a * (tight ? 0 : c.i === 10 ? 190 : 160);
};
const deeAt = (o, t, sinLoop, sinPhase) => {
  const j = t >= M ? M - 1 : t | 0, q = t - j;
  const F = A0 + (A1 - A0) * (t / M);
  const kt = (F - .6) / .3, k = kt <= 0 ? 0 : kt >= 1 ? 1 : kt * kt * (3 - 2 * kt);
  const lt = (F - .24) / .34, loop = lt <= 0 || lt >= 1 ? 0 : Math.sin(lt * Math.PI);
  const off = o * dBaseW * (1 + loop * sinLoop) + o * k * dTailSpread + (k ? k * Math.sin(F * 9 + sinPhase) * 6 : 0);
  const px = PX[j] + (PX[j + 1] - PX[j]) * q, py = PY[j] + (PY[j + 1] - PY[j]) * q;
  const nx = NRX[j] + (NRX[j + 1] - NRX[j]) * q, ny = NRY[j] + (NRY[j + 1] - NRY[j]) * q;
  let y = dCy + (py - 640) * dS + ny * off;
  if (dStretch && y < dFoot) y = dFoot - (dFoot - y) * dStretch;
  _dx = dCx + (px - 500) * dS + nx * off; _dy = y;
};
// Strand-level figure writers: write 151 (x, y) pairs directly into `out` (Float32Array) and return strand width. Zero allocations.
const figDee = (c, n, out) => {
  if (!n) prepDee(c);
  const o = n - 3, sinLoop = .5 + .06 * Math.sin(now * .6 + n * 1.7), sinPhase = now * .5 + n * 2.1;
  let a = PREV_A[n];
  if (a > 0) { deeAt(o, a, sinLoop, sinPhase); if (_dy >= c.y) a = 0; }
  while (a < 40) { deeAt(o, a + 1, sinLoop, sinPhase); if (_dy >= c.y) break; a++; }
  PREV_A[n] = a;
  let z = M, startT = 90;
  const pz = PREV_Z[n];
  if (pz > 91 && pz <= M) { deeAt(o, pz - 2, sinLoop, sinPhase); if (_dx < dLim) startT = pz - 1; }
  for (let t = startT; t <= M; t++) {
    deeAt(o, t, sinLoop, sinPhase);
    if (_dx >= dLim) {
      const v = _dx; deeAt(o, t - 1, sinLoop, sinPhase); const u = _dx;
      z = t - 1 + clamp((dLim - u) / (v - u || 1)); PREV_Z[n] = t; break;
    }
  }
  const doFlat = !tight && c.o > 0;
  let flatY = 0;
  if (doFlat) { deeAt(0, z, .5 + .06 * Math.sin(now * .6 + 5.1), now * .5 + 6.3); flatY = _dy + o * c.h * .066; }
  const span = z - a, co = c.o;
  for (let i = 0; i <= M; i++) {
    const f = i / M;
    deeAt(o, a + span * f, sinLoop, sinPhase);
    if (doFlat && f > .68) { const sk = smooth(clamp((f - .68) / .32)) * co; _dy = _dy + (flatY - _dy) * sk; }
    out[i * 2] = _dx; out[i * 2 + 1] = _dy;
  }
  return dW;
};
const FIG_STRAND = [
  figDee,
  (c, n, out) => {
    const r = room(c), q = 9 + n * 9, ins = 12 + n * 13, w = r.w - ins * 2, up = 10, R = 12, half = w / 2 - R, R12 = R * 1.2, L = 2 * (half + R12 + up), cx = r.x + r.w / 2, y = r.y + r.h + q, halfPi = Math.PI / 2;
    for (let i = 0; i <= M; i++) {
      const d = (i / M - .5) * L, s = d < 0 ? -1 : 1, m = d < 0 ? -d : d;
      let x, z;
      if (m < half) { x = m; z = 0; }
      else if (m < half + R12) { const b = (m - half) / R12 * halfPi; x = half + Math.sin(b) * R; z = -(1 - Math.cos(b)) * R; }
      else { x = half + R; z = -R - Math.min(up, m - half - R12); }
      out[i * 2] = cx + s * x; out[i * 2 + 1] = y + (z > -9 ? z : -9);
    }
    return 2.6;
  },
  (c, n, out) => {
    const row = BAR_ROW[n], x0 = barX(c), full = c.x + c.w - (tight ? 22 : c.w * .045) - x0, h = tight ? 9 : c.h * .034, y = barY(c, row) + BAR_OFF[n] * h * .98, span = full * BAR_LEN[n] / 80;
    for (let i = 0; i <= M; i++) { out[i * 2] = x0 + (i / M) * span; out[i * 2 + 1] = y; }
    return BAR_SINGLE[n] ? h * 2 : h + .6;
  },
  (c, n, out) => {
    const x0 = c.x, y0 = c.y + c.h * (tight ? .93 : .86) + (n - 3) * 11, x1 = rowX(c) - 22, y1 = rowY(c, n), dx = x1 - x0, dy = y1 - y0;
    const k0 = tight ? .12 : clamp((c.w * .03 + GETW + 20 + c.links[0]) / dx - .12, .3, .55), invK = 1 / (1 - k0), ph = now * .9 + n;
    for (let i = 0; i <= M; i++) {
      const f = i / M, kt = (f - k0) * invK, k = kt <= 0 ? 0 : kt >= 1 ? 1 : kt * kt * (3 - 2 * kt);
      out[i * 2] = x0 + dx * f; out[i * 2 + 1] = y0 + dy * k + Math.sin(f * 7 + ph) * 5 * Math.sin(f * Math.PI);
    }
    return tight ? 4 : 6.2;
  },
  (c, n, out) => {
    const r = room(c), x = r.x - (tight ? 12 : 30) - n * (tight ? 6 : 13), amp = tight ? 1.5 : 4, ph = now * 1.1 - n * .5, y0 = r.y + r.h * .02, dy = r.h * .96;
    for (let i = 0; i <= M; i++) { const f = i / M; out[i * 2] = x + Math.sin(f * 5 + ph) * amp; out[i * 2 + 1] = y0 + dy * f; }
    return tight ? 3 : 6;
  },
  (c, n, out) => {
    const r = room(c), q = (tight ? 6 : 16) + n * (tight ? 5 : 17) + Math.sin(now * 1.4 - n * .55) * (tight ? 2 : 5);
    const x = r.x - q, y = r.y - q, w = r.w + 2 * q, h = r.h + 2 * q, rad = Math.min(r.w * .18 + q, w / 2, h / 2);
    const a = w - 2 * rad, a2 = a / 2, b = h - 2 * rad, arc = Math.PI * rad / 2, L = 2 * (a + b) + 4 * arc, invR = rad ? 1 / rad : 0;
    const s1 = a2, s2 = s1 + arc, s3 = s2 + b, s4 = s3 + arc, s5 = s4 + a, s6 = s5 + arc, s7 = s6 + b, s8 = s7 + arc;
    for (let i = 0; i <= M; i++) {
      const d = (i / M) * L; let px, py;
      if (d <= s1) { px = x + w / 2 - d; py = y + h; }
      else if (d <= s2) { const k = (d - s1) * invR; px = x + rad - Math.sin(k) * rad; py = y + h - rad + Math.cos(k) * rad; }
      else if (d <= s3) { px = x; py = y + h - rad - (d - s2); }
      else if (d <= s4) { const k = (d - s3) * invR; px = x + rad - Math.cos(k) * rad; py = y + rad - Math.sin(k) * rad; }
      else if (d <= s5) { px = x + rad + (d - s4); py = y; }
      else if (d <= s6) { const k = (d - s5) * invR; px = x + w - rad + Math.sin(k) * rad; py = y + rad - Math.cos(k) * rad; }
      else if (d <= s7) { px = x + w; py = y + rad + (d - s6); }
      else if (d <= s8) { const k = (d - s7) * invR; px = x + w - rad + Math.cos(k) * rad; py = y + h - rad + Math.sin(k) * rad; }
      else { px = x + w - rad - (d - s8); py = y + h; }
      out[i * 2] = px; out[i * 2 + 1] = py;
    }
    return mix(5, 1.4, n / 6);
  },
  (c, n, out) => {
    const r = room(c), up = n < 3, q = up ? 12 + (2 - n) * (tight ? 7 : 13) : 12 + (n - 3) * (tight ? 7 : 13);
    const o12 = (n - 3) * 1.2, y0 = (tight ? r.y + r.h / 2 : c.y + c.h * .8) + o12, y1 = r.y + r.h / 2 + o12, yy = up ? r.y - q : r.y + r.h + q;
    const x0 = c.x - 4, x1 = c.x + c.w + 4, dx = x1 - x0;
    const a = tight ? r.x : r.x - 8, b = r.x + r.w, a0 = tight ? a - 24 : Math.max(a - c.w * .16, c.x + r.pad + GETW + 40 + c.links[0]);
    const invIn = 1 / (a - a0 - (tight ? 2 : c.w * .01)), invOut = 1 / (x1 - b - 8), wAmp = tight ? 1 : 1.5, ph = now * 1.2 + n;
    for (let i = 0; i <= M; i++) {
      const f = i / M, x = x0 + dx * f;
      const it = (x - a0) * invIn, inn = it <= 0 ? 0 : it >= 1 ? 1 : it * it * (3 - 2 * it);
      const ot = (x - b - 2) * invOut, oo = ot <= 0 ? 0 : ot >= 1 ? 1 : ot * ot * (3 - 2 * ot);
      const mid = y0 + (yy + Math.sin(f * 9 + ph) * wAmp - y0) * inn;
      out[i * 2] = x; out[i * 2 + 1] = mid + (y1 - mid) * oo;
    }
    return tight ? 2.6 : 4.6;
  },
  (c, n, out) => {
    const r = room(c), x0 = dayX(c, r), x1 = c.x + c.w - (tight ? 22 : c.w * .045), dx = x1 - x0;
    const yA = r.y + r.h + c.h * (tight ? .095 : .17), yB = c.y + c.h - (tight ? 24 : c.h * .09), gap = (yB - yA) / 6, y = yA + gap * n;
    const R = gap * .37, a = 9 / 24, s = Math.min(tight ? .075 : .05, 1.4 * R / dx), push = n <= 4 ? 1 + Math.sin(now * 1.3 - n * .6) * .06 : 0;
    const twoPi = 2 * Math.PI;
    for (let i = 0; i <= M; i++) {
      const f = i / M, k = clamp((f - .3) / .4);
      const ff = f < .3 ? f / .3 * (a - s) : f < .7 ? a - s + 2 * s * k : mix(a + s, 1, (f - .7) / .3);
      if (n > 4) { out[i * 2] = x0 + dx * ff; out[i * 2 + 1] = y; }
      else { const g0 = k * twoPi; out[i * 2] = x0 + dx * ff + Math.sin(g0) * R * 1.25; out[i * 2 + 1] = y - (1 - Math.cos(g0)) * R * push; }
    }
    return tight ? 2.6 : 4;
  },
  (c, n, out) => {
    const r = room(c), m = tight ? r.y + r.h + 64 : c.y + c.h * .83, gap = tight ? 11 : c.h * .032, x0 = c.x - 4, dx = c.w + 8;
    if (!n) { for (let i = 0; i <= M; i++) { out[i * 2] = x0 + dx * (i / M); out[i * 2 + 1] = m; } return tight ? 5 : 8; }
    const lane = Math.ceil(n / 2) * (n % 2 ? -1 : 1) * gap, L = .06 + n * .055 + (tight ? .1 : 0), Z = .97 - ((n * 3) % 7) * .05, invT = 1 / (tight ? .09 : .06);
    for (let i = 0; i <= M; i++) {
      const f = i / M, k1t = (f - L) * invT, k1 = k1t <= 0 ? 0 : k1t >= 1 ? 1 : k1t * k1t * (3 - 2 * k1t);
      const k2t = (f - Z) * invT + 1, k2 = k2t <= 0 ? 0 : k2t >= 1 ? 1 : k2t * k2t * (3 - 2 * k2t);
      out[i * 2] = x0 + dx * f; out[i * 2 + 1] = m + lane * k1 * (1 - k2);
    }
    return tight ? 2.4 : 3.6;
  },
  (c, n, out) => {
    const r = room(c), t = c.v ? c.v.currentTime : 0;
    spotAt(t); const tx = r.x + _sx * r.w + 5, ty = r.y + _sy * r.h + 12;
    spotAt(t - .06 * n - .12); const bx = r.x + _sx * r.w;
    const o = n - 3, y0 = c.y + c.h * (tight ? .93 : .942) + o * (tight ? 6 : 9), x0 = c.x - 4;
    const X1 = c.x + c.w * (tight ? .6 : .62), X2 = bx + r.w * .1 + o * 14, Y2 = c.y + c.h * (tight ? .99 : 1.04) + o * 8;
    for (let i = 0; i <= M; i++) {
      const f = i / M, g0 = 1 - f, g2 = g0 * g0, f2 = f * f, c0 = g2 * g0, c1 = 3 * g2 * f, c2 = 3 * g0 * f2, c3 = f2 * f;
      out[i * 2] = c0 * x0 + c1 * X1 + c2 * X2 + c3 * tx;
      out[i * 2 + 1] = (c0 + c1) * y0 + c2 * Y2 + c3 * ty;
    }
    return tight ? 2.6 : 4.4;
  },
];
FIG_STRAND.push(figDee);
let from = 0, to = 0, go = 1, cDirtyFull = true, cDx = 0, cDy = 0, cDw = 0, cDh = 0;
const pts = Array.from({ length: N }, () => new Float32Array((M + 1) * 2)), wid = new Float32Array(N), rgb = Array.from({ length: N }, () => new Float32Array(3));
const START = Array.from({ length: N }, () => new Float32Array((M + 1) * 2)), START_W = new Float32Array(N), START_C = Array.from({ length: N }, () => new Float32Array(3));
const strokePts = (p, a, z) => { g.beginPath(); g.moveTo(p[a * 2], p[a * 2 + 1]); for (let i = a + 1; i <= z; i++) g.lineTo(p[i * 2], p[i * 2 + 1]); g.stroke(); };
const ribbon = dt => {
  go = still ? 1 : Math.min(1, go + dt / .95);
  const b = CARDS[to], near = Math.min(120, b.w * .14) ** 2, invNear = 1 / near, fig = FIG_STRAND[to];
  const morphing = go < 1, checkMouse = to !== 2 && mx > -1e3, kg = smooth(go), thin = morphing ? Math.sin(go * Math.PI) ** .5 : 0;
  for (let n = 0; n < N; n++) {
    const p = pts[n], targetW = fig(b, n, p);
    if (morphing) {
      const S = START[n], base = go * 1.55 - n * .022;
      for (let i = 0; i <= M; i++) {
        const idx = i * 2, kt = base - (i / M) * .42, k = kt <= 0 ? 0 : kt >= 1 ? 1 : kt * kt * (3 - 2 * kt);
        let x = S[idx] + (p[idx] - S[idx]) * k, y = S[idx + 1] + (p[idx + 1] - S[idx + 1]) * k;
        if (checkMouse) { const dx = x - mx, dy = y - my, r = (dx * dx + dy * dy) * invNear; if (r < 1) { const q = (1 - r) * (1 - r) * .5; x += dx * q; y += dy * q; } }
        p[idx] = x; p[idx + 1] = y;
      }
      let w = START_W[n] + (targetW - START_W[n]) * kg;
      if (w > 6) w += (6 - w) * thin;
      wid[n] = w;
      const sc_ = START_C[n], bc = b.col[n], rc = rgb[n];
      rc[0] = sc_[0] + (bc[0] - sc_[0]) * kg; rc[1] = sc_[1] + (bc[1] - sc_[1]) * kg; rc[2] = sc_[2] + (bc[2] - sc_[2]) * kg;
    } else {
      if (checkMouse) {
        for (let i = 0; i <= M; i++) {
          const idx = i * 2, dx = p[idx] - mx, dy = p[idx + 1] - my, r = (dx * dx + dy * dy) * invNear;
          if (r < 1) { const q = (1 - r) * (1 - r) * .5; p[idx] += dx * q; p[idx + 1] += dy * q; }
        }
      }
      wid[n] = targetW;
      const bc = b.col[n], rc = rgb[n]; rc[0] = bc[0]; rc[1] = bc[1]; rc[2] = bc[2];
    }
  }
  let hasMediaBorder = false;
  for (let i = 0; i < MEDIA_CARDS.length; i++) if (MEDIA_CARDS[i].o > .02) { hasMediaBorder = true; break; }
  const cut = !morphing || from === to;
  g.setTransform(D * K, 0, 0, D * K, 0, 0);
  if (!cDirtyFull && cut && !hasMediaBorder && to !== 9) {
    const x0 = Math.floor(Math.min(cDx, b.x)) - 2, y0 = Math.floor(Math.min(cDy, b.y)) - 2;
    const x1 = Math.ceil(Math.max(cDx + cDw, b.x + b.w)) + 2, y1 = Math.ceil(Math.max(cDy + cDh, b.y + b.h)) + 2;
    g.clearRect(x0, y0, x1 - x0, y1 - y0);
    cDx = b.x; cDy = b.y; cDw = b.w; cDh = b.h;
  } else {
    g.clearRect(0, 0, W, H);
    if (cut && !hasMediaBorder && to !== 9) { cDirtyFull = false; cDx = b.x; cDy = b.y; cDw = b.w; cDh = b.h; } else cDirtyFull = true;
  }
  g.lineJoin = 'round';
  if (hasMediaBorder) {
    g.lineWidth = 1;
    for (let i = 0; i < MEDIA_CARDS.length; i++) {
      const c = MEDIA_CARDS[i]; if (c.o <= .02) continue;
      const r = room(c), k = smooth(c.o);
      g.strokeStyle = c.i === 4 || c.i > 6 ? `rgb(0 0 0 / ${.1 * k})` : `rgb(255 255 255 / ${.12 * k})`;
      g.beginPath(); g.roundRect(mix(c.x - 1, r.x, k) - .5, mix(c.y - 1, r.y, k) - .5, mix(c.w + 2, r.w, k) + 1, mix(c.h + 2, r.h, k) + 1, 12 * k + .5); g.stroke();
    }
  }
  g.save();
  if (cut) { g.beginPath(); g.roundRect(b.x, b.y, b.w, b.h, 16); g.clip(); }
  g.lineCap = to === 2 && go > .9 ? 'butt' : 'round';
  const beamBase = now * .1, beatK = dt === 1 / 60 ? .02 : 1 - Math.pow(.98, Math.max(0, dt) * 60);
  for (let n = 0; n < N; n++) {
    g.strokeStyle = morphing ? `rgb(${rgb[n][0] + .5 | 0},${rgb[n][1] + .5 | 0},${rgb[n][2] + .5 | 0})` : b.colStr[n];
    g.lineWidth = wid[n]; strokePts(pts[n], 0, M);
    const beat = !morphing && b.beam && (to !== 7 || n < 5) ? 1 : 0;
    b.beat = mix(b.beat || 0, beat, beatK);
    if (b.beat > .999 && beat) b.beat = 1;
    if (b.beat > .02 && beat) {
      const a = Math.floor((beamBase + n * .37) % 1.15 * M), z = a + 13 < M ? a + 13 : M;
      if (a < M) { g.strokeStyle = b.beat === 1 ? b.beamFull : b.beamPre + b.beat + ')'; strokePts(pts[n], a, z); }
    }
  }
  if (to === 9 && go > .8) {
    const x = pts[3][M * 2], y = pts[3][M * 2 + 1], z = (tight ? 1.1 : 1.9) * smooth(seg(go, .8, 1));
    g.translate(x - 5 * z, y - 10 * z); g.scale(z, z); g.beginPath();
    g.moveTo(CURSOR_PTS[0], CURSOR_PTS[1]);
    for (let i = 2; i < CURSOR_PTS.length; i += 2) g.lineTo(CURSOR_PTS[i], CURSOR_PTS[i + 1]);
    g.closePath(); g.lineJoin = 'round'; g.lineWidth = 2.4; g.strokeStyle = '#fff'; g.stroke(); g.fillStyle = '#0a0a0a'; g.fill();
  }
  g.restore();
};
const send = i => {
  for (let n = 0; n < N; n++) { START[n].set(pts[n]); START_C[n][0] = rgb[n][0]; START_C[n][1] = rgb[n][1]; START_C[n][2] = rgb[n][2]; }
  START_W.set(wid); from = to; to = i; go = 0;
};

const SEQ = [-1, 0, 6, 3, 1, 2, 4, 7, 8, 9, 5, 10], VIDEO_STARTS = [0, 3.6, 0, 0, .2, 0, .2, .4, 0, 0, 0];
let layoutGen = 0, stopped = false, rafId = 0, settled = false, needDraw = true, lastPointerNow = -1e9, lastDrawT = 0;
const wake = (pointer = false) => {
  if (pointer) lastPointerNow = now;
  needDraw = true; lastDrawT = 0;
  if (!stopped && !document.hidden && !rafId) { last = 0; rafId = requestAnimationFrame(tick); }
};
const show_ = (i, top) => { if (i === open) return; const old = open; if (i < 0) { const s = slotOf[old]; sc = was = clamp(SY[s] + SH[s] / 2 - H / 2, 0, far()); if (old === 0 || top) sc = was = 0; home = sc > far() * .5 ? 10 : 0; } fling = 0; glide = -1; open = i; syncOrder(); if (i >= 0) { hydrate(CARDS[i]); videoLive = true; ensureWrite(CARDS[i]); } send(i < 0 ? home : i); for (let n = 0; n < CARDS.length; n++) { const c = CARDS[n]; c.hit.setAttribute('aria-expanded', n === i); if (n === i && c.v && !still) c.v.currentTime = VIDEO_STARTS[n]; } next = now + 9; wake(); };
const seen = i => { const c = CARDS[i], y = c.y + c.h / 2; return y > 0 && y < H; };
const step = d => { if (open < 0 && d > 0) return show_(SEQ.slice(1).find(seen) ?? 0); show_(SEQ[(SEQ.indexOf(open) + d + SEQ.length) % SEQ.length]); };
const roll = d => { sc = clamp(sc + d, 0, far()); glide = -1; wake(); };

// ---- Hands: press opens, dragging moves, scrolling goes through them one by one.
const mark = () => { auto = false; }; // the first press, scroll or key ends the tour for good
const under = (x, y) => { let best = null; for (let i = 0; i < CARDS.length; i++) { const c = CARDS[i]; if (x > c.x && x < c.x + c.w && y > c.y && y < c.y + c.h && (!best || c.up > best.up)) best = c; } return best; };
addEventListener('pointerdown', e => { if (e.button || e.target.closest?.('a, #install-cmd')) return; mark(); wake(true); const x = e.clientX / K, y = e.clientY / K, c = under(x, y); fling = 0; if (c) press = { c, ly: y, x, y, gx: (x - c.x) / c.w, gy: (y - c.y) / c.h }; });
addEventListener('pointermove', e => { mx = e.clientX / K; my = e.clientY / K; wake(true); if (!press) return; mark(); if (e.pointerType === 'touch') { if (open < 0) { roll(press.ly - my); fling = mix(fling, (press.ly - my) * 60, .4); press.moved = press.moved || Math.abs(my - press.y) > 8; } press.ly = my; return; } if (!held && open < 0 && Math.hypot(mx - press.x, my - press.y) > 6) { held = press.c; held.e.classList.add('held'); } if (held) { const a = slotOf[held.i]; let b = -1; for (let s = 0; s < 11; s++) { const sy = SY[s] - sc; if (mx > SX[s] && mx < SX[s] + SW[s] && my > sy && my < sy + SH[s]) { b = s; break; } } if (b >= 0 && b !== a) { const t = order[a]; order[a] = order[b]; order[b] = t; syncOrder(); } } });
addEventListener('pointerup', e => { mark(); if (held) { held.e.classList.remove('held'); } else if (press) { const d = press.y - e.clientY / K; if (e.pointerType === 'touch' && open < 0 && press.moved) ; else if (e.pointerType === 'touch' && Math.abs(d) > 40) step(Math.sign(d)); else if (Math.hypot(e.clientX / K - press.x, e.clientY / K - press.y) < 8) show_(press.c.i === open ? -1 : press.c.i); } press = held = null; if (e.pointerType === 'touch') mx = -1e4; wake(); });
addEventListener('pointercancel', () => { held?.e.classList.remove('held'); press = held = null; wake(); }); document.addEventListener('pointerleave', () => { mx = -1e4; wake(); });
let wheel = 0, quiet = 0; addEventListener('wheel', e => { if (e.ctrlKey) return; e.preventDefault(); mark(); wake(); const t = performance.now(); if (t - quiet < 750) { if (open < 0) quiet = Math.max(quiet, t - 650); return; } if (open < 0) { roll(e.deltaY * (e.deltaMode ? 30 : 1)); return; } wheel += e.deltaY + e.deltaX; if (Math.abs(wheel) > 40) { step(Math.sign(wheel)); wheel = 0; quiet = t; } }, { passive: false });
addEventListener('keydown', e => { if (e.metaKey || e.ctrlKey || e.altKey) return; if (['ArrowRight', 'ArrowDown', 'PageDown'].includes(e.key)) step(1); else if (['ArrowLeft', 'ArrowUp', 'PageUp'].includes(e.key)) step(-1); else if (e.key === 'Escape') show_(-1); else return; mark(); wake(); });
// Enter, Space and screen readers press the button itself; the pointer is handled above.
for (const c of CARDS) c.hit.addEventListener('click', e => { if (e.detail) return; mark(); show_(c.i === open ? -1 : c.i); });

addEventListener('focusout', () => { ringed = null; show(ring, 0); wake(); });
addEventListener('focusin', e => { mark(); wake(); const c = CARDS.find(c => c.hit === e.target); if (c && c.hit.matches(':focus-visible')) { ringed = c; show(ring, 1); } if (!c || open >= 0 || (c.y >= 0 && c.y + c.h <= H)) return; const s = slotOf[c.i]; glide = clamp(SY[s] + SH[s] / 2 - H / 2, 0, far()); });

// ---- Drawing a pane. Nothing here changes a size, so the browser never lays out or repaints while things move:
// a pane and its recording are sheets as big as the window that are moved, scaled and clipped.
const clip = (w, h, r) => `inset(0 ${W - w}px ${H - h}px 0 round ${r}px)`;
const paint = (c, geo) => {
  const o = c.o, strip = c.h < H * .21;
  if (geo) c.e.style.clipPath = clip(c.w, c.h, 16);
  if (!c.media) show(c.faceEl, 1 - seg(o, 0, .45));
  show(c.more, seg(o, .5, .95));
  if (c.sky && geo) c.sky.style.transform = `scale(${c.w / W},${c.h / H})`;
  let fk = 1;
  if (c.media) { fk = clamp((H * .22 - c.h) / (H * .04)) * (1 - o); show(c.fit, fk); show(c.film, 1 - fk); }
  if (c.fit && (geo || (c.media && fk > .003 && c.fk <= .003))) {
    if (!c.media || fk > .003) {
      const pad = Math.min(c.w, c.h) * .065 + 7, foot = c.small && !strip ? 32 : 0, z = (c.i === 0 || c.i === 10) && !strip ? hero(c, _H).z : Math.min((c.w - pad * 2) / c.fw, (c.h - pad * 2 - foot) / c.fh);
      put(c.fit, pad - 5 * z, pad - 4 * z, z);
    }
    if (c.small) { const sv = strip ? 0 : 1; show(c.small, sv); if (sv && (geo || !c.smVis)) put(c.small, 20, c.h - 36); c.smVis = sv; }
  }
  if (c.i === 8 || c.i === 9) { const bg = o < .01 && c.h > H * .2 ? '#fff' : c.bg; if (bg !== c.was) c.e.style.background = c.was = bg; }
  if (c.marks && (geo || (o < .45 && c.do >= .45)) && o < .45) {
    const pad = c.w * .07, w = c.w - 2 * pad, h = c.h - 2 * pad, a = w * .15, b = Math.min(a, h * .38), gap = h * .12;
    for (let n = 0; n < c.marks.length; n++) { const m = c.marks[n], z = Math.min(a / 100, b / (100 / m.ratio)); put(m, c.w / 2 + (n % 4 - 1.5) * w * .24 - 50 * z, c.h / 2 + (n < 4 ? -1 : 1) * (b + gap) / 2 - 50 / m.ratio * z, z); }
  }
  if (c.media && 1 - fk > .003) { // the recording, filling its pane at rest and whole when it is open
    const [cx, cy, cw, ch] = c.crop, r = room(c), vw = Math.max(c.w / cw, c.h / ch * c.ratio), vh = vw / c.ratio, k = smooth(o), fw = mix(c.w + 2, r.w, k), fh = mix(c.h + 2, r.h, k), iw = mix(vw, r.w / (1 - (c.zoom || 0)), k), ix = mix(-cx * vw - (c.left ? 0 : (vw * cw - c.w) / 2), -(c.zoom || 0) * iw, k), iy = mix(-cy * vh - Math.max(0, vh * ch - c.h) * .3, 0, k);
    put(c.film, mix(-1, r.x - c.x, k), mix(-1, r.y - c.y, k)); c.film.style.clipPath = clip(fw, fh, 12 * k); put(c.media, ix, iy, iw / 1280);
  }
  c.fk = fk;
  if (c.phone && (o > 0 || c.do > 0)) { const r = room(c.full), z = r.w / 434; put(c.film, r.x - c.full.x - 8 * z, r.y - c.full.y - 8 * z + (1 - smooth(o)) * 80); }
};
// Pure-JS layout metrics for an open pane (zero DOM writes); DOM styles are applied lazily in ensureWrite when opened.
const planOpen = c => {
  const x = OPEN_X, y = OPEN_Y, w = OPEN_W, h = OPEN_H, f = c.full = { ...c, x, y, w, h, o: 1 }, r = room(f, {});
  const z = tight ? headZ(w) : Math.min(w * (c.size || (c.i === 3 || c.i === 2 ? .068 : .074)), h * .16);
  const fs = tight ? 17 : Math.max(18, Math.min(24, w * .0165));
  const deep = z * 1.84 + (tight ? 14 : 22) + fs * 2.56 + 22 + 48;
  const top = c.i === 0 || c.i === 10 ? h - r.pad - deep - (c.i === 0 && installCmd ? 36 : tight && c.i === 10 ? 68 : 0) : c.i === 1 && !tight ? (h - deep) / 2 : r.pad;
  c.get = [r.pad, top + deep - 48]; c.top = top; c._openR = r; c._openZ = z; c._openFs = fs;
};
const ensureWrite = c => {
  if (c.writtenGen === layoutGen) return;
  c.writtenGen = layoutGen;
  if (!c.t && c.i !== 10) {
    c.t = (c.tags || []).map((label, k) => {
      const tag = document.createElement('div'); tag.className = 'tag';
      if (c.logoTags) { const logo = LOGOS[k].cloneNode(true); logo.removeAttribute('style'); tag.append(logo, label); } // The wall has already moved the original; its copy stands beside the name.
      else if (c.htmlTags) tag.innerHTML = label;
      else tag.textContent = label;
      return tag;
    });
    if (c.t.length) c.more.append(...c.t);
  }
  const f = c.full, x = f.x, y = f.y, w = f.w, h = f.h, r = c._openR, z = c._openZ, fs = c._openFs, top = c.top;
  c.head.style.cssText = `left:${r.pad}px;top:${top}px;font-size:${z}px`;
  c.p.style.cssText = `left:${r.pad + 2}px;top:${top + z * 1.84 + (tight ? 14 : 22)}px;font-size:${fs}px;width:${tight ? w - 2 * r.pad : Math.min(w * .3, 400)}px`;
  if (c.extra) { const [a, b, u] = c.view, iw = r.w / u; put(c.film, r.x - x, r.y - y); c.film.style.width = r.w + 'px'; c.film.style.height = r.h + 'px'; c.film.style.borderRadius = '14px'; c.v.style.width = iw + 'px'; put(c.v, -a * iw, -b * iw / 1.6); }
  if (c.phone) { c.film.style.width = 450 * r.w / 434 + 'px'; c.film.style.height = 922 * r.w / 434 + 'px'; }
  if (c.i === 10) return;
  for (let n = 0; n < c.t.length; n++) {
    const t = c.t[n];
    if (c.i === 7) { t.style.fontSize = (tight ? 14 : 19) + 'px'; if (n < 7) put(t, r.x - x, dayY(f, n, r) - y - (tight ? 9 : 12)); }
    else if (c.i === 8) t.style.fontSize = (tight ? 13 : 16) + 'px';
    else if (c.i === 0) t.style.fontSize = '17px';
    else if (c.i === 2) { t.style.fontSize = (tight ? 15 : 19) + 'px'; put(t, barX(f) - x, barY(f, n) - y - (tight ? 9 : h * .034) - (tight ? 26 : 36)); }
    else { const sz = tight ? 22 : Math.min(h * .075, w * .038); t.style.fontSize = sz + 'px'; put(t, rowX(f) - x, rowY(f, n) - y - sz * .6); }
  }
  if (c.i === 7) { const t9 = c.t[7], t9w = t9.offsetWidth; put(t9, mix(dayX(f, r), f.x + f.w - (tight ? 22 : f.w * .045), 9 / 24) - f.x - t9w / 2, dayY(f, 0, r) - f.y - (dayY(f, 1, r) - dayY(f, 0, r)) * .74 - (tight ? 24 : 32)); }
};
// Labels that hold on to a strand.
const F8_TIGHT = [[.02, 0], [.55, 5], [.59, 6]], F8_WIDE = [[.028, 0], [.5, 5], [.5, 6]];
const follow = c => {
  if (!c.t) return;
  const so = seg(go, .85, 1);
  if (c.i === 8) {
    const map = tight ? F8_TIGHT : F8_WIDE;
    for (let n = 0; n < c.t.length; n++) {
      const t = c.t[n], e = pts[map[n][1]], j = Math.round(map[n][0] * M);
      put(t, e[j * 2] - c.x, e[j * 2 + 1] - c.y - (n === 2 ? -8 : tight ? 22 : 28)); show(t, so);
    }
  } else {
    const vis = tight ? 0 : so;
    for (let n = 0; n < c.t.length; n++) { const t = c.t[n]; put(t, pts[n][M * 2] - c.x + 12, pts[n][M * 2 + 1] - c.y - 10); show(t, vis); }
  }
};

const B = { x: 0, y: 0, k: 0, dx: -1e9, dy: -1e9, dark: -1 };
let sDx = -1e9, sDy = -1e9, sDw = -1, sDh = -1, sDo = -1, rDx = -1e9, rDy = -1e9, rDw = -1, rDh = -1;
const draw = dt => {
  let moving = !!(held || press || fling || glide >= 0 || ringed || to === 9 || open === 0 || open === 8 || open === 10);
  if (open < 0) { if (fling && !press) { sc = clamp(sc + fling * dt, 0, far()); fling *= Math.exp(-dt * 3); if (Math.abs(fling) < 8) fling = 0; } if (glide >= 0) { sc = mix(sc, glide, still ? 1 : 1 - Math.exp(-dt * 6)); if (Math.abs(sc - glide) < .5) glide = -1; }
    const d = sc - was; was = sc; if (d) { moving = true; for (let i = 0; i < 11; i++) if (CARDS[i] !== held) CARDS[i].y -= d; B.y -= d; for (let n = 0; n < N; n++) { const S = START[n], p = pts[n]; for (let i = 1; i < p.length; i += 2) { S[i] -= d; p[i] -= d; } } }
    const h = sc > far() * (home ? .42 : .58) ? 10 : 0; if (h !== home) { home = h; send(h); moving = true; } }
  // At rest one recording plays: the one under the pointer, or else the first in view. The others hold still.
  let lead = -1;
  if (open < 0) {
    const hMin = H * .18, yMax = H * .8, yMin = H * .2;
    for (let i = 0; i < VIDEO_CARDS.length; i++) {
      const c = VIDEO_CARDS[i];
      if (c.h >= hMin && c.y < yMax && c.y + c.h > yMin) {
        if (lead < 0) lead = c.i;
        if (mx > c.x && mx < c.x + c.w && my > c.y && my < c.y + c.h) { lead = c.i; break; }
      }
    }
  }
  const eoOpen = still ? 1 : 1 - Math.exp(-dt * 7), eoClose = still ? 0 : Math.exp(-dt * 9), eup = 1 - Math.exp(-dt * 14), hdt = dt * .5;
  let lit = held;
  for (let i = 0; i < 11; i++) {
    const c = CARDS[i];
    placeTo(c);
    let x = _px, y = _py, w = _pw, h = _ph;
    if (c === held) { x = mx - press.gx * c.w; y = my - press.gy * c.h; }
    if (still || !c.w) { c.x = x; c.y = y; c.w = w; c.h = h; }
    else if (c.x !== x || c.y !== y || c.w !== w || c.h !== h || c.vx || c.vy || c.vw || c.vh) {
      const stiff = c === held ? 900 : 220, damp = c === held ? 56 : 28;
      for (let s = 0; s < 2; s++) {
        c.vx += ((x - c.x) * stiff - c.vx * damp) * hdt; c.x += c.vx * hdt;
        c.vy += ((y - c.y) * stiff - c.vy * damp) * hdt; c.y += c.vy * hdt;
        c.vw += ((w - c.w) * stiff - c.vw * damp) * hdt; c.w += c.vw * hdt;
        c.vh += ((h - c.h) * stiff - c.vh * damp) * hdt; c.h += c.vh * hdt;
      }
      // A pane that has all but arrived has arrived: from then on it costs nothing.
      if (Math.abs(x - c.x) + Math.abs(y - c.y) + Math.abs(w - c.w) + Math.abs(h - c.h) < .05 && Math.abs(c.vx) + Math.abs(c.vy) + Math.abs(c.vw) + Math.abs(c.vh) < 1) {
        c.x = x; c.y = y; c.w = w; c.h = h; c.vx = c.vy = c.vw = c.vh = 0;
      } else moving = true;
    }
    if (still) c.o = c.i === open ? 1 : 0;
    else { c.o = c.i === open ? (c.o > 0 ? c.o : 0) + (1 - c.o) * eoOpen : c.o * eoClose; if (c.o < .002) c.o = 0; else if (c.o > .998) c.o = 1; if (c.o !== (c.i === open ? 1 : 0)) moving = true; }
    if (c === held || c.up) { c.up = mix(c.up, c === held ? 1 : 0, eup); if (c.up < .002) c.up = 0; if (c.up !== (c === held ? 1 : 0)) moving = true; if (!lit && c.up) lit = c; }
    if (c.lazy && (c.o > 0 || (!c.phone && !c.extra && c.y < H * 1.12 && c.y + c.h > -H * .12))) hydrate(c);
    if (c.v) { const on = videoLive && !still && (open < 0 ? c.i === lead : c.i === open); if (on && c.v.paused) c.v.play().catch(() => {}); else if (!on && !c.v.paused) c.v.pause(); }
    if (c.o && c.follow) follow(c);
    const geo = c.w !== c.dw || c.h !== c.dh, sized = geo || c.o !== c.do;
    if (!sized && c.x === c.dx && c.y === c.dy && c.up === c.dup) continue;
    // Skip DOM writes for panes completely outside the viewport (once already placed offscreen).
    if ((c.y >= H || c.y + c.h <= 0) && (c.dy >= H || c.dy + c.dh <= 0) && c.dw > 0) continue;
    const st = c.e.style;
    st.transform = c.up ? `translate3d(${c.x + c.w * c.up * .015}px,${c.y + c.h * c.up * .015}px,0) scale(${1 - c.up * .03})` : `translate3d(${c.x}px,${c.y}px,0)`;
    const z = c.i === open ? 5 : c.up > .05 ? 7 : c.o > .05 ? 4 : 1;
    if (z !== c.z) st.zIndex = c.z = z;
    if (sized) paint(c, geo);
    c.dx = c.x; c.dy = c.y; c.dw = c.w; c.dh = c.h; c.do = c.o; c.dup = c.up;
  }
  if (lit) {
    if (lit.w !== sDw) { shade.style.width = lit.w + 'px'; sDw = lit.w; }
    if (lit.h !== sDh) { shade.style.height = lit.h + 'px'; sDh = lit.h; }
    if (lit.x !== sDx || lit.y !== sDy) { put(shade, lit.x, lit.y); sDx = lit.x; sDy = lit.y; }
  }
  const so = lit ? lit.up : 0;
  if (so !== sDo) { show(shade, so); sDo = so; }
  if (ringed && (ringed.w !== rDw || ringed.h !== rDh || ringed.x !== rDx || ringed.y !== rDy)) {
    if (ringed.w !== rDw) { ring.style.width = ringed.w + 'px'; rDw = ringed.w; }
    if (ringed.h !== rDh) { ring.style.height = ringed.h + 'px'; rDh = ringed.h; }
    put(ring, ringed.x, ringed.y); rDx = ringed.x; rDy = ringed.y;
  }
  // The one button: under the words of whichever pane is speaking.
  const c = CARDS[open < 0 ? home : open];
  let spX, spY;
  if (open >= 0) { spX = c.get[0]; spY = c.get[1]; } else { const h0 = hero(c, _H); spX = h0.sx; spY = h0.sy; }
  const btx = c.x + spX, bty = c.y + spY, k = B.k && !still ? 1 - Math.exp(-dt * 13) : 1;
  B.k = 1; B.x = mix(B.x, btx, k); B.y = mix(B.y, bty, k);
  if (Math.abs(B.x - btx) + Math.abs(B.y - bty) < .05) { B.x = btx; B.y = bty; } else moving = true;
  if (B.x !== B.dx || B.y !== B.dy) { put(get, B.x, B.y); B.dx = B.x; B.dy = B.y; }
  if (c.dark !== B.dark) { get.style.background = c.dark ? '#0a0a0a' : '#fff'; get.style.color = c.dark ? '#fff' : '#0a0a0a'; B.dark = c.dark; }
  // Beside the button, only the links there is room for.
  if (c.note) {
    let cw, ch;
    if (open < 0) { placeTo(c); cw = _pw; ch = _ph; } else { cw = c.full.w; ch = c.full.h; }
    const left = open < 0 && cw <= ch * 1.12 ? 0 : cw - spX - GETW - 32;
    let sum = 0, fit = 0; for (let i = 0; i < c.links.length; i++) if ((sum += c.links[i] + 4) < left) fit++;
    if (fit !== c.fits) { c.fits = fit; const chs = c.note.children; for (let n = 0; n < chs.length; n++) chs[n].style.visibility = n < fit ? '' : 'hidden'; }
  }
  const inc = dt * 5, dec = -dt * 9;
  for (let i = 0; i < 11; i++) {
    const d = CARDS[i], on = d === c && (open < 0 || go > .35) && !(open === 10 && !tight);
    d.n = still ? +on : clamp(d.n + (on ? inc : dec));
    if (d.n !== (on ? 1 : 0)) moving = true;
    if (d.note && (d.n || d.dn > 0)) {
      if (B.x !== d.nbx || B.y !== d.nby || GETW !== d.ngw) { put(d.note, B.x + GETW + 20, B.y + 4); d.nbx = B.x; d.nby = B.y; d.ngw = GETW; }
      if (d.n !== d.dn) { show(d.note, d.n); }
    }
    if (d.i === 0 && installCmd && (d.n || d.dn > 0)) {
      if (B.x !== d.ibx || B.y !== d.iby) { put(installCmd, B.x, B.y + 56); d.ibx = B.x; d.iby = B.y; }
      if (d.n !== d.dn) { show(installCmd, d.n); }
    }
    d.dn = d.n;
  }
  const z = CARDS[10], zo = open === 10 ? seg(go, .8, 1) * seg(z.o, .8, 1) : 0;
  if (zo || z.out) {
    let x = z.x + 24;
    for (let n = 0; n < z.t.length; n++) {
      const t = z.t[n];
      if (tight) { const ok = n > 0 && n < 6 && n !== 4; put(t, x - 8, z.y + z.h - 78); show(t, ok ? zo : 0); if (ok) x += t._w || t.offsetWidth; }
      else { put(t, pts[n][M * 2] + 6, pts[n][M * 2 + 1] - 20); show(t, zo); }
    }
    put(legal, tight ? z.x + 14 : B.x + GETW + 20, tight ? z.y + z.h - 42 : B.y + 4); show(legal, zo);
  }
  z.out = zo;
  ribbon(dt);
  if (go < 1) moving = true;
  settled = !moving;
};
let GETW = 0, fitMeasured = false;
new ResizeObserver(entries => {
  const w = entries[0]?.borderBoxSize?.[0]?.inlineSize, nw = w ? Math.round(w) : get.offsetWidth;
  if (nw !== GETW) { GETW = nw; wake(); }
}).observe(get);
const size = () => {
  // Phase 1: batch ALL DOM writes before any layout reads to avoid forced synchronous reflow loops.
  tight = innerWidth < innerHeight * .95; layoutGen++;
  // Under the smallest size the panes are laid out for, the whole page is drawn at that size and made smaller.
  K = Math.min(1, ...(tight ? [innerWidth / 375, innerHeight / 740] : [innerWidth / 1000, innerHeight / 560])); W = innerWidth / K; H = innerHeight / K; Object.assign(document.body.style, { width: W + 'px', height: H + 'px', transform: K < 1 ? `scale(${K})` : '' }); document.documentElement.classList.toggle('tight', tight); sc = was = clamp(sc, 0, far()); G = tight ? 6 : 10; D = Math.min(2, devicePixelRatio); canvas.width = W * K * D; canvas.height = H * K * D; canvas.style.width = W + 'px'; canvas.style.height = H + 'px';
  cacheSlots(); cDirtyFull = true; PREV_A.fill(0); PREV_Z.fill(0);
  for (let i = 0; i < 11; i++) { const c = CARDS[i]; placeTo(c); c.x = _px; c.y = _py; c.w = _pw; c.h = _ph; c.vx = c.vy = c.vw = c.vh = c.dw = 0; c.e.style.width = W + 'px'; c.e.style.height = H + 'px'; if (c.media && c.film) { c.film.style.width = W + 'px'; c.film.style.height = H + 'px'; } planOpen(c); }
  // Phase 2: batch ALL layout reads in a single layout pass.
  GETW = get.offsetWidth;
  if (!fitMeasured) { for (let i = 0; i < 11; i++) { const c = CARDS[i]; if (c.fit) { c.fw = c.fit.offsetWidth; c.fh = c.fit.offsetHeight; } } fitMeasured = true; }
  for (let i = 0; i < 11; i++) { const c = CARDS[i]; c.links = c.note ? Array.from(c.note.children, a => a.offsetWidth) : []; c.fits = -1; }
  if (tight) for (let i = 0; i < CARDS[10].t.length; i++) CARDS[10].t[i]._w = CARDS[10].t[i].offsetWidth;
  if (open >= 0) ensureWrite(CARDS[open]);
  B.k = 0; B.dx = -1e9;
  wake();
};
const tick = t => {
  rafId = 0;
  if (stopped || document.hidden) return;
  if (!last) last = t;
  const pointerActive = now - lastPointerNow < .26;
  if (!needDraw && settled && !pointerActive && lastDrawT && t - lastDrawT < 41) {
    if (!(auto && now + (t - last) / 1000 > next)) { rafId = requestAnimationFrame(tick); return; }
  }
  const rawDt = (t - last) / 1000, dt = lastDrawT ? Math.min(.05, Math.max(0, rawDt)) : Math.min(.034, Math.max(0, rawDt));
  last = t; lastDrawT = t; now += dt;
  if (!needDraw && settled && !pointerActive && !still) ribbon(dt);
  else { needDraw = false; draw(dt); }
  if (stopped) return;
  if (auto && now > next && !document.hidden) { if (open === 10) { auto = false; show_(-1, true); } else step(1); }
  if (still && settled && !needDraw) return;
  if (!document.hidden) rafId = requestAnimationFrame(tick);
};
document.addEventListener('visibilitychange', () => {
  if (document.hidden) { if (rafId) { cancelAnimationFrame(rafId); rafId = 0; } }
  else if (!stopped) { last = 0; lastDrawT = 0; wake(); }
});
// ---- Deferred media hydration: keep cold paint free of off-screen images and eager video decode.
let videoLive = false;
const hydrate = c => {
  if (!c?.lazy) return;
  c.lazy = false;
  const img = c.e.querySelector('img[data-src]');
  if (img) { img.loading = 'eager'; img.src = img.dataset.src; delete img.dataset.src; }
  if (c.v?.dataset.poster) {
    const p = c.v.dataset.poster;
    c.v.poster = still ? p.replace('.webp', '-still.webp') : p;
    delete c.v.dataset.poster;
  }
};
const hydrateAll = () => CARDS.forEach(hydrate);
for (const c of CARDS) c.lazy = Boolean(c.e.querySelector('img[data-src], video[data-poster]'));
const armVideo = () => {
  if (videoLive) return;
  videoLive = true;
  if (!still && open < 0 && CARDS[1].v && CARDS[1].v.currentTime === 0) CARDS[1].v.currentTime = 5.5;
  wake();
};
const scheduleVideo = () => setTimeout(() => {
  if (typeof requestIdleCallback === 'function') requestIdleCallback(armVideo, { timeout: 500 });
  else armVideo();
}, 400);
if (document.readyState === 'complete') scheduleVideo();
else addEventListener('load', scheduleVideo, { once: true });
for (const ev of ['pointerdown', 'wheel', 'keydown']) addEventListener(ev, armVideo, { once: true, passive: true });

addEventListener('resize', size); size(); draw(0); document.documentElement.classList.add('ready'); next = 7;
// scripts/share.mjs stops the clock and films the page a frame at a time.
window.wall = { CARDS, draw: dt => { now += dt; draw(dt); }, show: show_, stop: () => { auto = false; stopped = true; now = 0; hydrateAll(); if (rafId) { cancelAnimationFrame(rafId); rafId = 0; } }, get open() { return open; }, get order() { return order; }, get scroll() { return sc; }, far, get home() { return home; } };
if (!stopped && !document.hidden && !rafId) rafId = requestAnimationFrame(tick);
