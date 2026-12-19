// The home page is one walk with the dog, from dawn to night. Scrolling moves the camera along a ridge where
// Diri's windows stand, and each window plays a recording of the real app (media/) when you reach it.

// ── The land, in dots ──
// A camera (x, y, z, in world points) and an hour (0 dawn, 1 day, 2 dusk, 3 night) say what is seen.
// Pictures have one character per dot and face right. The letters other than # take a colour of their own.
const WALK = [
  ['...##..', '...###.', '...##..', '..###..', '.#####.', '.####.#', '#.###..', '..###..', '..###..', '..####.', '.##.##.', '.#...#.', '##...#.', '#....##'],
  ['...##..', '...###.', '...##..', '..###..', '..####.', '..####.', '..###.#', '..###..', '..###..', '..###..', '..#.##.', '.##.#..', '.#..##.', '.......'],
  ['...##..', '...###.', '...##..', '..###..', '..####.', '..####.', '..#.##.', '..###..', '..###..', '..###..', '..###..', '..#.#..', '..##.#.', '..##...'],
  ['...##..', '...###.', '...##..', '..###..', '..####.', '.#####.', '.####..', '..###..', '..###..', '..###..', '..###..', '..#.#..', '.##.##.', '....#..'],
];
const TROT = [
  ['........#..', '#.......###', '.#.....####', '.########..', '..#######..', '..##...##..', '.#......#..', '#........#.'],
  ['........#..', '.#......###', '.#.....####', '.########..', '..#######..', '..##...##..', '...#..#....', '...#..#....'],
];
const AGENT = [
  ['.#######.', '.###.#.#.', '.#######.', '#########', '.#######.', '..#...#..'],
  ['.#######.', '.###.#.#.', '.#######.', '#########', '.#######.', '...#.#...'],
];
const DOG = [
  ['........#..', '........###', '#......####', '.########..', '..#######..', '..##...##..', '..#.....#..', '..#.....#..'],
  ['........#..', '#.......###', '.#.....####', '.########..', '..#######..', '..##...##..', '..#.....#..', '..#.....#..'],
];
const BLOCK = ['bbbbb', 'bbbbb', 'bbbbb'];
const HOUSE = [
  '.....................',
  '..........r....bbb...',
  '........rrrrr..bbb...',
  '......rrrrrrrrrbbb...',
  '....rrrrrrrrrrrrr....',
  '..rrrrrrrrrrrrrrrrr..',
  'rrrrrrrrrrrrrrrrrrrrr',
  '..bbbbbbbbbbbbbbbbb..',
  '..bbbbbbbbbbbbbbbbb..',
  '..bbwwwbbbbbbwwwbbb..',
  '..bbwwwbbbbbbwwwbbb..',
  '..bbwwwbb...bwwwbbb..',
  '..bbbbbbb...bbbbbbb..',
  '..bbbbbbb...bbbbbbb..',
  '..bbbbbbb...bbbbbbb..',
  '..bbbbbbb...bbbbbbb..',
];
const BRICKS = HOUSE.flatMap((row, y) => [...row].flatMap((mark, x) => mark === '.' ? [] : [[x, y]])).sort((a, b) => b[1] - a[1] || a[0] - b[0]);
const NOISE = `float hash(vec2 p) { p = fract(p * vec2(123.34, 456.21)); p += dot(p, p + 45.32); return fract(p.x * p.y); }
float noise(vec2 p) { vec2 i = floor(p), f = fract(p); f = f * f * (3. - 2. * f);
  return mix(mix(hash(i), hash(i + vec2(1, 0)), f.x), mix(hash(i + vec2(0, 1)), hash(i + vec2(1, 1)), f.x), f.y); }
float fbm(vec2 p) { return noise(p) * .55 + noise(p * 2.1 + 7.) * .3 + noise(p * 4.3 + 3.) * .15; }`;
const LAND = `precision highp float;
uniform vec2 size, cam, sun; uniform float cell, zoom, time, night, light, R; uniform vec3 gold, rose, plum, blue; uniform vec4 words[3]; uniform float hush;
${NOISE}
float mid(float x) { return -520. - 120. * sin(x * .0016 + .9) - 46. * sin(x * .0047 + 2.) ; }
float far(float x) { return -620. - 190. * fbm(vec2(x * .0034 + 3., 1.)) - 50. * sin(x * .0018); }
float near(float x) { return -70. - 60. * sin(x * .0021 + 2.4) - 24. * sin(x * .0062); }
void main() {
  vec2 id = floor(gl_FragCoord.xy), p = (id + .5) * cell, c0 = size * .5;
  vec2 w = (p - c0) / zoom + cam;
  float zf = mix(1., zoom, .35); vec2 f = vec2((p.x - c0.x) / zf + cam.x * .3, w.y);
  float fy = far(f.x);
  float my = mid(w.x), ny = near(w.x), v = 0.; vec3 c = rose;
  vec2 s = vec2(sun.x * size.x, 0.); s.y = max((far((s.x - c0.x) / zf + cam.x * .3) - cam.y) * zoom + c0.y - sun.y, 108.); float d = length(p - s);
  if (f.y < fy && w.y < my) {
    float low = exp((f.y - fy) / 150.);
    v = exp(-max(d - R, 0.) / mix(170., 90., night)) * mix(.62, .22, night) + low * .20 * (1. - night * .4);
    float cloud = smoothstep(.5, .78, fbm(vec2(f.x * .0038 - time * .005, f.y * .024)));
    v += cloud * .34 * mix(exp(-d / 520.), .6, .25) * (1. - night * .6);
    c = mix(mix(plum, rose, low), gold, exp(-d / 210.));
    c = mix(c, blue, night * .7);
    if (d < R) { v = .96; c = mix(gold, mix(vec3(1), plum, light), night * .7); }
    float st = fract(sin(dot(id, vec2(12.9898, 78.233))) * 43758.5453);
    if (st > .986 && d > R + 12.) { float a = night * (.4 + .3 * sin(time * 1.3 + st * 900.)); if (a > v) { v = a; c = mix(vec3(.95), plum, light); } }
  } else if (w.y < my) {
    float e = f.y - fy; v = .12 + .40 * exp(-e / 18.) * (.35 + .65 * exp(-abs(p.x - s.x) / 420.)) + .06 * noise(p * .04);
    c = mix(plum, rose, exp(-abs(p.x - s.x) / 300.) * .8); c = mix(c, blue, night * .5);
  } else {
    float g = step(0., w.y - ny), top = mix(my, ny, g), e = w.y - top;
    float wind = fbm(vec2(w.x * .007 - time * .2, w.y * .026 + g * 4.));
    v = .13 + .10 * g + .40 * smoothstep(.42, .78, wind) + .36 * exp(-e / 10.);
    c = mix(mix(rose, gold, smoothstep(.5, .85, wind) * .7 * exp(-abs(p.x - s.x) / 800.)), plum, smoothstep(0., 420., w.y - my) * .75);
    c = mix(c, blue, night * .45);
  }
  v *= smoothstep(0., 90., p.y);
  float o = 999.; for (int i = 0; i < 3; i++) o = min(o, length(max(max(words[i].xy - p, p - words[i].zw), 0.)));
  v *= 1. - hush * (1. - smoothstep(6., 80., o));
  gl_FragColor = vec4(c, sqrt(clamp(v, 0., 1.)));
}`;
const DOTS = `precision highp float;
uniform vec2 size, grid; uniform float dpr, cell, light; uniform sampler2D land, actors;
void main() {
  vec2 px = vec2(gl_FragCoord.x, size.y * dpr - gl_FragCoord.y) / dpr, id = floor(px / cell);
  vec4 dot = texture2D(land, (id + .5) / grid), who = texture2D(actors, (id + .5) / grid);
  if (who.a > .75) dot = who; else if (who.a > .25) dot.a = 0.;
  float r = cell * .47 * dot.a, a = 1. - smoothstep(r - .5 / dpr, r + .5 / dpr, length(px - (id + .5) * cell));
  a *= smoothstep(0., .3, dot.a) * mix(1., .92, light);
  gl_FragColor = vec4(dot.rgb * a, a);
}`;
const ridge = x => -520 - 120 * Math.sin(x * .0016 + .9) - 46 * Math.sin(x * .0047 + 2);
// gold, rose, plum, blue, the sun's height (share of the view), its size, how much night
const HOURS = {
  dark: [
    { gold: [.98, .80, .66], rose: [.87, .56, .55], plum: [.50, .41, .60], blue: [.55, .65, .84], y: 44, R: 62, night: 0 },
    { gold: [1, .95, .80], rose: [.56, .72, .86], plum: [.34, .50, .70], blue: [.55, .65, .84], y: 230, R: 44, night: 0 },
    { gold: [1, .62, .40], rose: [.90, .42, .42], plum: [.46, .30, .56], blue: [.55, .65, .84], y: -18, R: 84, night: .1 },
    { gold: [.85, .88, 1], rose: [.46, .50, .74], plum: [.30, .32, .56], blue: [.45, .55, .84], y: 300, R: 28, night: 1 },
  ],
  light: [
    { gold: [.95, .52, .28], rose: [.86, .42, .45], plum: [.55, .45, .70], blue: [.42, .52, .78], y: 44, R: 62, night: 0 },
    { gold: [.96, .66, .20], rose: [.34, .58, .84], plum: [.40, .56, .80], blue: [.42, .52, .78], y: 230, R: 44, night: 0 },
    { gold: [.96, .44, .16], rose: [.84, .30, .38], plum: [.50, .34, .64], blue: [.42, .52, .78], y: -18, R: 84, night: .1 },
    { gold: [.36, .40, .72], rose: [.40, .42, .72], plum: [.36, .36, .66], blue: [.34, .42, .74], y: 300, R: 28, night: .85 },
  ],
};
const lerp = (a, b, t) => Array.isArray(a) ? a.map((v, i) => v + (b[i] - v) * t) : a + (b - a) * t;
class World {
  constructor(canvas) {
    const gl = this.gl = canvas.getContext('webgl', { alpha: true, antialias: false, powerPreference: 'low-power' }); this.canvas = canvas; this.ok = !!gl; if (!gl) return;
    const build = source => { const program = gl.createProgram();
      for (const [type, code] of [[gl.VERTEX_SHADER, 'attribute vec2 p; void main() { gl_Position = vec4(p, 0, 1); }'], [gl.FRAGMENT_SHADER, source]]) { const s = gl.createShader(type); gl.shaderSource(s, code); gl.compileShader(s); if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) console.error(gl.getShaderInfoLog(s)); gl.attachShader(program, s); }
      gl.bindAttribLocation(program, 0, 'p'); gl.linkProgram(program); const at = {};
      return { use: () => gl.useProgram(program), set: values => { for (const [n, v] of Object.entries(values)) { at[n] ??= gl.getUniformLocation(program, n); const a = [v].flat(); if (a.length > 4) gl.uniform4fv(at[n], a); else gl[`uniform${a.length}f`](at[n], ...a); } }, int: (n, v) => gl.uniform1i(gl.getUniformLocation(program, n), v) }; };
    this.land = build(LAND); this.dots = build(DOTS);
    gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer()); gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 3, -1, -1, 3]), gl.STATIC_DRAW); gl.enableVertexAttribArray(0); gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);
    const tex = unit => { const t = gl.createTexture(); gl.activeTexture(gl.TEXTURE0 + unit); gl.bindTexture(gl.TEXTURE_2D, t); for (const [k, v] of [[gl.TEXTURE_MIN_FILTER, gl.NEAREST], [gl.TEXTURE_MAG_FILTER, gl.NEAREST], [gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE], [gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE]]) gl.texParameteri(gl.TEXTURE_2D, k, v); return t; };
    this.back = tex(0); tex(1); this.target = gl.createFramebuffer(); this.dots.use(); this.dots.int('land', 0); this.dots.int('actors', 1); this.size();
  }
  size() { const gl = this.gl, b = this.canvas.getBoundingClientRect(), dpr = Math.min(devicePixelRatio || 1, 2); this.w = b.width; this.h = b.height; this.dpr = dpr; this.cell = b.width < 700 ? 4 : 5; this.canvas.width = Math.round(b.width * dpr); this.canvas.height = Math.round(b.height * dpr);
    this.cols = Math.ceil(this.w / this.cell); this.rows = Math.ceil(this.h / this.cell); this.cells = new Uint8Array(this.cols * this.rows * 4);
    for (const u of [1, 0]) { gl.activeTexture(gl.TEXTURE0 + u); gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, this.cols, this.rows, 0, gl.RGBA, gl.UNSIGNED_BYTE, null); }
    gl.bindFramebuffer(gl.FRAMEBUFFER, this.target); gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, this.back, 0); }
  clear() { this.cells.fill(0); }
  // art at a place in the view, standing on its bottom row. Letters other than # come from colours.
  put(art, x, y, colour, flip = false, colours = {}, keep = () => true) {
    const high = art.length, wide = art[0].length, left = Math.round(x / this.cell - wide / 2), bottom = Math.round(y / this.cell) - 1, on = [], { cols, rows, cells } = this;
    for (let j = 0; j < high; j++) for (let i = 0; i < wide; i++) { const m = art[j][flip ? wide - 1 - i : i]; if (m !== '.' && keep(i, j)) on.push([left + i, bottom - high + 1 + j, m === '#' ? colour : colours[m] ?? colour]); }
    const at = (a, b) => a < 0 || b < 0 || a >= cols || b >= rows ? -1 : (b * cols + a) * 4;
    for (const [a, b] of on) for (let dy = -1; dy < 2; dy++) for (let dx = -1; dx < 2; dx++) { const i = at(a + dx, b + dy); if (i >= 0 && cells[i + 3] < 200) cells[i + 3] = 128; }
    for (const [a, b, c] of on) { const i = at(a, b); if (i >= 0) { cells.set(c, i); cells[i + 3] = 255; } }
  }
  see(x, y) { const c = this.cam; return [(x - c.x) * c.z + this.w / 2, (y - c.y) * c.z + this.h / 2]; }
  draw({ cam, hour, time, light, words, hush = 1, sunx = .93 }) {
    const gl = this.gl, set = HOURS[light ? 'light' : 'dark'], k = Math.min(2.9999, Math.max(0, hour)), a = set[Math.floor(k)], b = set[Math.floor(k) + 1], t = k % 1, m = n => lerp(a[n], b[n], t);
    gl.activeTexture(gl.TEXTURE1); gl.texSubImage2D(gl.TEXTURE_2D, 0, 0, 0, this.cols, this.rows, gl.RGBA, gl.UNSIGNED_BYTE, this.cells);
    gl.bindFramebuffer(gl.FRAMEBUFFER, this.target); gl.viewport(0, 0, this.cols, this.rows);
    this.land.use(); this.land.set({ size: [this.w, this.h], cam: [cam.x, cam.y], zoom: cam.z, cell: this.cell, time, light: light ? 1 : 0, night: m('night'), gold: m('gold'), rose: m('rose'), plum: m('plum'), blue: m('blue'), hush, sun: [sunx, m('y')], R: m('R') * (this.w < 700 ? .6 : 1), words });
    gl.drawArrays(gl.TRIANGLES, 0, 3);
    gl.bindFramebuffer(gl.FRAMEBUFFER, null); gl.viewport(0, 0, this.canvas.width, this.canvas.height);
    this.dots.use(); this.dots.set({ size: [this.w, this.h], grid: [this.cols, this.rows], dpr: this.dpr, cell: this.cell, light: light ? 1 : 0 }); gl.drawArrays(gl.TRIANGLES, 0, 3);
  }
}

// ── The walk ──
const $ = (s, root = document) => root.querySelector(s), $$ = (s, root = document) => [...root.querySelectorAll(s)];
const pale = matchMedia('(prefers-color-scheme: light)'), slim = matchMedia('(max-width: 900px)'), film = $('.film'), view = $('.view'), button = $('.pause');
const clamp = (v, a = 0, b = 1) => Math.min(b, Math.max(a, v)), ease = t => t * t * t * (10 + t * (6 * t - 15));
const HOUR = { intro: 0, pages: .3, model: .9, line: 1.3, panes: 1.95, family: 2.45, phone: 3, home: 3 };

class Walk {
  constructor() {
    this.world = new World($('.land', view));
    this.stops = $$('.stop', view).map(el => ({ el, name: el.dataset.stop, win: $('.win', el), words: $('.words', el), built: 0 }));
    // The opening looks at the same window the first take plays in.
    this.stops[0].of = this.stops[1]; this.p = 0; this.time = 40; this.beat = 0; this.paused = false;
    this.crew = []; this.size(); this.p = this.target();
    addEventListener('scroll', () => this.wake(), { passive: true });
    addEventListener('resize', () => { this.size(); this.wake(); });
    document.addEventListener('visibilitychange', () => document.hidden ? this.play(null) : this.wake());
    pale.addEventListener('change', () => { for (const s of this.stops) { s.video?.remove(); s.video = null; } this.now = null; this.wake(); });
    new IntersectionObserver(([e]) => { this.seen = e.isIntersecting; document.body.classList.toggle('walking', this.seen); if (this.seen) this.wake(); else this.play(null); }, { rootMargin: '-64px 0px 0px' }).observe(view);
    // Something inside a stop was reached with the keyboard: go there.
    view.addEventListener('focusin', e => { const i = this.stops.findIndex(s => s.el.contains(e.target)); if (i >= 0 && Math.round(this.target()) !== i) scrollTo({ top: film.offsetTop + this.stops[i].at }); });
    button.hidden = false; button.addEventListener('click', () => { this.paused = !this.paused; button.setAttribute('aria-pressed', this.paused); button.setAttribute('aria-label', this.paused ? 'Play' : 'Pause'); this.now = null; this.wake(); });
  }
  // Where the camera stands at each stop, so that the words and the window both have their place.
  size() {
    const vw = view.clientWidth, vh = view.clientHeight, small = slim.matches, edge = Math.max(small ? 20 : 32, (vw - 1200) / 2), head = small ? 56 : 64; let x = 0;
    this.vw = vw; this.vh = vh; this.small = small;
    for (const s of this.stops) {
      if (s.name === 'intro') continue;
      const wide = s.win?.classList.contains('wide') && !small; s.w = s.name === 'home' ? 420 : s.name === 'phone' ? 300 : wide ? 1120 : 440; s.h = s.name === 'phone' ? 634 : wide ? 700 : 600;
      s.x = x + s.w / 2; x += s.w + (small ? 260 : s.name === 'family' ? 760 : 560); if (s.win) { s.win.style.width = `${s.w}px`; s.win.style.height = `${s.h}px`; }
    }
    const roof = small ? 58 : 84;
    for (const s of this.stops) {
      const on = s.of ?? s, box = s.words; box.style.top = ''; box.style.translate = 'none'; const high = box.offsetHeight, wide = on.w > 1000; let z, top, at = vw / 2;
      if (s.name === 'home') { z = small ? .36 : Math.min(.5, vw / 3300); top = vh * .66; at = vw * (small ? .62 : .8); }
      else if (small || wide) { top = box.offsetTop + high + roof - (s.name === 'phone' && !small ? 40 : 0); z = Math.min(1.1, (vh - top - (small ? 14 : 24)) / on.h, (vw - (small ? 28 : edge * 2)) / on.w); if (small && s.name === 'intro') z = Math.min(1.1, (vw - 28) / on.w); if (!small) at = edge + on.w * z / 2; }
      else { z = Math.min(1.15, (vh - head - roof - 28) / on.h); at = vw - edge - Math.max(on.w * z / 2 + 40, 360); top = (vh + head + roof - on.h * z) / 2 - 8; box.style.top = `${(vh + head - high) / 2}px`; }
      s.cam = { z, x: on.x - (at - vw / 2) / z, y: (s.name === 'home' ? -520 : -on.h) - (top - vh / 2) / z }; s.top = top;
      // Where the dog is walked to: beside the window if there is room, or else on its roof.
      const gap = vw - at - on.w * z / 2;
      s.walker = s.name === 'home' ? on.x + (small ? -30 : -60) / z : s.name === 'phone' && small ? on.x + 34 / z : on.x + on.w / 2 + (gap > 190 ? Math.min(gap * .6, 260) : s.name === 'phone' ? -on.w * z - 120 : -44) / z;
      const v = view.getBoundingClientRect(), over = [...box.children].filter(e => e.offsetWidth).slice(0, 3).map(e => { const r = e.getBoundingClientRect(); return [r.left - v.left - 10, r.top - v.top - 4, r.right - v.left + 10, r.bottom - v.top + 4]; });
      while (over.length < 3) over.push(over[0]); s.clear = over.flat(); if (s.name === 'intro' && this.p === undefined) this.p = 0;
    }
    // One screen and a bit of scrolling from stop to stop; the opening and the first take share a window, so less.
    let at = 0; this.stops.forEach((s, i) => { if (i) at += vh * (i === 1 ? .75 : small ? 1.05 : 1.25); s.at = Math.round(at); });
    film.style.height = `${at + vh}px`; $$('.mark', film).forEach((m, i) => { m.style.top = `${this.stops[i].at}px`; });
    if (this.world.ok) this.world.size();
  }
  target() { const y = scrollY - film.offsetTop, s = this.stops; let i = 0; while (i < s.length - 2 && y >= s[i + 1].at) i++; return i + clamp((y - s[i].at) / (s[i + 1].at - s[i].at)); }
  wake() { if (!this.frame && !document.hidden && this.seen !== false) this.frame = requestAnimationFrame(now => this.tick(now)); }
  tick(now) {
    this.frame = 0; if (this.seen === false) return; const dt = Math.min(64, now - (this.last ?? now)), to = this.target(), off = to - this.p; this.last = now;
    // The camera follows the wheel with a little weight, so a notch is a glide and not a jump.
    this.p = Math.abs(off) < .0004 ? to : to - off * Math.exp(-dt / 70);
    const still = this.p === to;
    if (!this.paused) this.time += dt / 1000;
    if (now - (this.stepped ?? 0) > 98 && !this.paused) { this.stepped = now; this.beat++; }
    if (!still || now - (this.drawn ?? 0) > 48) { this.drawn = now; this.draw(); }
    // Once home, whatever is still being built gets finished.
    if (this.p > this.stops.length - 1.4) for (const s of this.stops) s.built = Math.min(1, s.built + dt / 2200);
    this.act(); if (!this.paused || !still) this.wake();
  }
  // The one window that is being looked at plays, from its beginning; the next one is fetched.
  act() {
    const i = Math.round(this.p), s = this.stops[i]; if (this.now === s) return; this.now = s;
    const on = s.of ?? s; this.load(on); if (this.ready) this.load(this.stops[i + 1]); this.play(on);
  }
  load(s) {
    if (!s?.el.dataset.clip || s.video) return;
    const v = s.video = document.createElement('video'); v.muted = v.loop = v.playsInline = true; v.preload = 'auto'; v.tabIndex = -1; v.setAttribute('aria-hidden', 'true');
    v.src = `/assets/clips/${s.el.dataset.clip}-${pale.matches ? 'light' : 'dark'}-${s.w > 1000 ? 'wide' : 'narrow'}.mp4`;
    v.addEventListener('playing', () => { if (!this.ready) { this.ready = true; this.load(this.stops[Math.round(this.p) + 1]); } }); v.addEventListener('timeupdate', () => { s.built = Math.max(s.built, v.duration ? v.currentTime / v.duration / .82 : 0); });
    s.win.append(v);
  }
  play(one) {
    for (const s of this.stops) { const on = s === one && !this.paused; s.el.classList.toggle('on', on); if (s.video) on ? s.video.play().catch(() => {}) : s.video.pause(); }
    if (!one) this.now = null;
  }
  // The way along the ridge, up over every roof on it.
  path(x) { let y = ridge(x); for (const s of this.stops) if (s.win && (this.small || s.name !== 'phone')) { const d = Math.max(s.x - s.w / 2 - x, x - s.x - s.w / 2), t = clamp(1 - d / 40); y += (-s.h - y) * t * t * (3 - 2 * t); } return y; }
  // While the pages turn the camera goes in to them, and it is back out in time for the answer.
  close(cam) {
    const s = this.stops[1], t = s.video?.currentTime ?? 0, k = this.small ? 0 : ease(clamp((t - 3.2) / 1.9)) * (1 - ease(clamp((t - 11.6) / 1.7))) * clamp(1 - Math.abs(this.p - 1) * 2.4);
    if (!k) return; const z = Math.min(1.5, (this.vh - s.top - 20) / 490), x = 678 + s.x - s.w / 2, from = cam.z, left = (s.x - s.w / 2 - cam.x) * from;
    cam.z = from * (z / from) ** k; cam.x = s.x - s.w / 2 - (left + (-678 * z - left) * k) / cam.z; cam.y = -s.h - (s.top - this.vh / 2) / cam.z;
  }
  draw() {
    const { stops, world, vw, vh, p } = this, i = Math.min(stops.length - 2, Math.floor(p)), k = ease(clamp((p - i - .1) / .8)), a = stops[i], b = stops[i + 1];
    const A = a.cam, B = b.cam, far = Math.abs((b.of ?? b).x - (a.of ?? a).x), dip = far > 1 ? 1 - .42 * Math.sin(Math.PI * k) ** 1.5 : 1, mix = (u, v) => u + (v - u) * k, cam = { x: mix(A.x, B.x), y: mix(A.y, B.y), z: Math.exp(mix(Math.log(A.z), Math.log(B.z))) * dip };
    this.close(cam); world.cam = cam; const light = pale.matches;
    stops.forEach((s, j) => {
      const seen = clamp(1 - Math.abs(p - j) * 4.2); s.words.style.opacity = seen; s.words.style.translate = `${(j - p) * 160}px 0`; s.words.classList.toggle('away', seen < .5);
      if (!s.win) return; const [x, y] = [(s.x - s.w / 2 - cam.x) * cam.z + vw / 2, (-s.h - cam.y) * cam.z + vh / 2], off = x > vw || x + s.w * cam.z < 0; s.off = off;
      s.win.style.transform = off ? 'translateX(-9999px)' : `translate(${x}px, ${y}px) scale(${cam.z})`;
      if (off && s.video && s.video.currentTime && s !== this.now) s.video.currentTime = 0;
    });
    if (!world.ok) return;
    world.clear(); const ink = light ? [18, 18, 20] : [255, 255, 255], night = clamp(mix(HOUR[a.name], HOUR[b.name]) - 1.9), glow = light ? [240, 150, 60] : [255, 214, 140];
    const colours = { b: light ? [214, 108, 112] : [222, 148, 140], r: light ? [140, 112, 180] : [146, 122, 176] }, bodies = [light ? [214, 106, 70] : [232, 130, 96], light ? [58, 110, 220] : [122, 168, 255], ink], c = world.cell;
    const house = (s, x, y, built) => { const n = Math.round(BRICKS.length * clamp(built)), set = new Set(BRICKS.slice(0, n).map(([u, v]) => v * 100 + u)); world.put(HOUSE, x, y, ink, false, { ...colours, w: built >= 1 && night > 0 ? glow : light ? [190, 180, 210] : [70, 62, 84] }, (u, v) => set.has(v * 100 + u)); };
    for (const s of stops) {
      if (!s.win || s.name === 'phone' || s.off) continue;
      const [x, y] = world.see(s.x - s.w / 2, -s.h), w = s.w * cam.z, left = x + c * 13, pile = x + w * (w > 620 ? .62 : .48), door = left + c * 16, done = s.built >= 1;
      house(s, left, y, s.built); if (w < c * 60) continue;
      if (!done) for (const [dx, dy] of [[0, 0], [6, 0], [3, 4]]) world.put(BLOCK, pile + (9 + dx) * c, y - dy * c, ink, false, colours);
      const run = Math.max(8, Math.round((pile - door) / c)); for (let n = 0; n < (w > 620 ? 2 : 1); n++) {
        const u = done ? run * (n ? .8 : .35) : (this.beat + n * run * .9) % (2 * run), back = u > run, at = door + (back ? 2 * run - u : u) * c; // out to the pile, and back with a brick
        world.put(AGENT[done ? 0 : this.beat & 1], at, y, bodies[n], back); if (back) world.put(BLOCK, at, y - 6 * c, ink, false, colours);
      }
    }
    const home = stops.at(-1), hx = home.x + 70 / home.cam.z; { const [x, y] = world.see(hx, ridge(hx)); house(home, x, y + 10, 1); }
    const x = mix(a.walker, b.walker), step = Math.floor(x * cam.z / 9), moving = p !== this.target(), [sx, sy] = world.see(x, this.path(x)), dog = x - 15 * c / cam.z, dy = world.see(dog, this.path(dog))[1], pace = ((Math.floor(x / 22) % 4) + 4) % 4;
    world.put(moving ? WALK[pace] : WALK[2], sx, sy, ink); world.put(moving ? TROT[pace & 1] : DOG[this.beat >> 2 & 1], sx - 15 * c, dy, ink);
    const near = stops[Math.round(p)], hush = clamp(1 - Math.abs(p - Math.round(p)) * 4.2);
    world.draw({ cam, hour: mix(HOUR[a.name], HOUR[b.name]), time: this.time, light, words: near.clear, hush });
  }
}
// Without motion the page is the same stops one after another, each with a picture of its best moment
// (home.css), and one still view of the walk behind the opening.
function rest() {
  const world = new World($('.land', view)); if (!world.ok) return; document.documentElement.classList.add('at-rest');
  const words = $('.stop[data-stop="intro"] .words', view), draw = () => {
    const low = view.clientWidth < 700 ? words.getBoundingClientRect().bottom - view.getBoundingClientRect().top + 130 : 380; world.canvas.style.height = `${low + 240}px`;
    world.size(); const { w, h, cell: c } = world, light = pale.matches, ink = light ? [18, 18, 20] : [255, 255, 255], cam = world.cam = { x: 700, y: ridge(700 + w * .3) - (low - h / 2), z: 1 }, at = x => world.see(x, ridge(x));
    const top = world.canvas.getBoundingClientRect(), clear = [...words.children].slice(0, 3).flatMap(e => { const r = document.createRange(); r.selectNodeContents(e); const b = r.getBoundingClientRect(); return [b.left - 10, b.top - top.top - 4, b.right + 10, b.bottom - top.top + 4]; });
    const x = cam.x + w * .5 - Math.min(120, w * .2), [sx, sy] = at(x), dog = at(x - 15 * c); world.clear(); world.put(WALK[2], sx, sy, ink); world.put(DOG[1], dog[0], dog[1], ink);
    world.draw({ cam, hour: 0, time: 40, light, words: clear });
  };
  draw(); addEventListener('resize', draw); pale.addEventListener('change', draw);
}
if (matchMedia('(prefers-reduced-motion: no-preference)').matches) window.walk = new Walk(); else rest();
