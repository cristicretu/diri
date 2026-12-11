// The share video: the home page’s hero, acted out once. render(t) draws any moment of it, and
// t = LONG is t = 0 again. Agents work, one needs you, you answer on the phone, it carries on.
const $ = selector => document.querySelector(selector), $$ = selector => [...document.querySelectorAll(selector)];
export const LONG = 9.6;
const ASKS = 2, UP = 2.9, RING = 3.75, PRESS = 4.75, WORKS = 4.9, DOWN = 5.8;
// While the phone is up, what it hides starts over. That is how the loop closes.
const BEHIND = 3.5, SEEN = 5.9;

// Diri’s own spring (stiffness 300, damping 30) and the site’s --ease.
const spring = t => t <= 0 ? 0 : 1 - Math.exp(-15 * t) * (Math.cos(8.66 * t) + 15 / 8.66 * Math.sin(8.66 * t));
const clamp = x => Math.min(1, Math.max(0, x));
const ease = x => {
  x = clamp(x); let low = 0, high = 1, s = x;
  for (let i = 0; i < 24; i++) { const at = 3 * (1 - s) ** 2 * s * .16 + 3 * (1 - s) * s * s * .3 + s ** 3; if (at < x) low = s; else high = s; s = (low + high) / 2; }
  return 1 - (1 - s) ** 3;
};

for (const loader of $$('.loader')) loader.innerHTML = [0, 1, 2, 7, 4, 3, 6, 5, 4].map(i => `<i style="--i:${i}"></i>`).join('');
for (const [part, file] of [['.next-composer', 'phone-chat-dark-702.webp']]) $(part).style.cssText += `background-image:url('/assets/app/${file}');background-position:0 calc(-1003 * var(--u))`;

// The landscape and its people are scene.js’s own, read from it so the two cannot drift apart.
const source = await (await fetch('/scene.js')).text();
const { LAND, DOTS, WALK, TROT, AGENT, BLOCK, HOUSE, BRICKS } = await import(URL.createObjectURL(new Blob([source.slice(0, source.indexOf('const still =')), 'export { LAND, DOTS, WALK, TROT, AGENT, BLOCK, HOUSE, BRICKS };'], { type: 'text/javascript' })));
const W = 1200, H = 630, CELL = 7, HORIZON = 326, RISE = 96, SEED = 1.3, COLS = Math.ceil(W / CELL), ROWS = Math.ceil(H / CELL);
const gl = $('canvas').getContext('webgl', { alpha: true, antialias: false, preserveDrawingBuffer: true });
const build = code => {
  const program = gl.createProgram();
  for (const [type, text] of [[gl.VERTEX_SHADER, 'attribute vec2 p; void main() { gl_Position = vec4(p, 0, 1); }'], [gl.FRAGMENT_SHADER, code]]) {
    const shader = gl.createShader(type); gl.shaderSource(shader, text); gl.compileShader(shader); gl.attachShader(program, shader);
  }
  gl.bindAttribLocation(program, 0, 'p'); gl.linkProgram(program);
  if (!gl.getProgramParameter(program, gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(program));
  return { use: () => gl.useProgram(program), set: values => { for (const [name, v] of Object.entries(values)) gl[`uniform${[v].flat().length}f`](gl.getUniformLocation(program, name), ...[v].flat()); }, unit: (name, i) => gl.uniform1i(gl.getUniformLocation(program, name), i) };
};
const land = build(LAND), dots = build(DOTS), cells = new Uint8Array(COLS * ROWS * 4);
gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer()); gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 3, -1, -1, 3]), gl.STATIC_DRAW);
gl.enableVertexAttribArray(0); gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);
const [ground] = [0, 1].map(unit => {
  const made = gl.createTexture(); gl.activeTexture(gl.TEXTURE0 + unit); gl.bindTexture(gl.TEXTURE_2D, made);
  for (const [key, value] of [[gl.TEXTURE_MIN_FILTER, gl.NEAREST], [gl.TEXTURE_MAG_FILTER, gl.NEAREST], [gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE], [gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE]]) gl.texParameteri(gl.TEXTURE_2D, key, value);
  gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, COLS, ROWS, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
  return made;
});
const target = gl.createFramebuffer(); gl.bindFramebuffer(gl.FRAMEBUFFER, target); gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, ground, 0);
land.use(); land.set({ size: [W, H], cell: CELL, horizon: HORIZON, rise: RISE, seed: SEED, end: 300, text: [560, 190], light: 0, night: 0 });
dots.use(); dots.set({ size: [W, H], grid: [COLS, ROWS], dpr: 1, cell: CELL, light: 0 }); dots.unit('land', 0); dots.unit('actors', 1);

// The middle hill, the same curve as mid() in the shader, as a row of dots.
const hill = col => {
  const x = (col + .5) * CELL, t = clamp((x / W - .3) / .65);
  return Math.floor((HORIZON - 4 - t * t * (3 - 2 * t) * RISE * .55 - 34 * (.5 + .3 * Math.sin(x * .0061 + SEED) + .2 * Math.sin(x * .0137 + SEED * 2))) / CELL);
};
const top = Math.floor(HORIZON / CELL) - 1, house = 97, site = house - 6;

// Each agent goes from its pile to the house and back, a dot every tenth of a second, in exactly one loop.
// Claude’s walk is shorter by the time it spends waiting for you.
const trip = (beat, far, offset, wait = 0, from = 0) => {
  let b = (beat + offset) % 96;
  if (wait) { const start = (from + offset) % 96; b = b < start ? b : b < start + wait ? start : b - wait; }
  const rest = Math.floor((96 - wait) / 2) - far;
  if (b < far) return { x: site - far + b, dir: 1, carry: true };
  if (b < far + rest) return { x: site, dir: -1, carry: false };
  if (b < 2 * far + rest) return { x: site - (b - far - rest), dir: -1, carry: false };
  return { x: site - far, dir: 1, carry: true };
};

const cast = t => {
  cells.fill(0);
  const ink = [255, 255, 255], colours = { b: [222, 148, 140], r: [146, 122, 176], w: [70, 62, 84] };
  const put = (art, left, bottom, colour, flip, keep = () => true) => {
    const high = art.length, wide = art[0].length, on = [];
    for (let y = 0; y < high; y++) for (let x = 0; x < wide; x++) {
      const mark = art[y][flip ? wide - 1 - x : x];
      if (mark !== '.' && keep(x, y)) on.push([left + x, bottom - high + 1 + y, mark === '#' ? colour : colours[mark]]);
    }
    const at = (x, y) => x < 0 || y < 0 || x >= COLS || y >= ROWS ? -1 : (y * COLS + x) * 4;
    for (const [x, y] of on) for (let dy = -1; dy < 2; dy++) for (let dx = -1; dx < 2; dx++) { const i = at(x + dx, y + dy); if (i >= 0) cells[i + 3] = 128; }
    for (const [x, y, c] of on) { const i = at(x, y); if (i >= 0) { cells.set(c, i); cells[i + 3] = 255; } }
  };
  const beat = Math.floor(t * 10 + 1e-6), since = (beat - Math.round(BEHIND * 10) + 96) % 96;
  const claudeWait = Math.round((WORKS - ASKS) * 10), claudeAt = b => trip(b, 29, 92, claudeWait, Math.round(ASKS * 10)), codexAt = b => trip(b, 44, 66), claude = claudeAt(beat), codex = codexAt(beat);

  // Bricks land when an agent reaches the house, and the count starts over behind the phone.
  const arrive = [0, 1].map(i => { for (let b = 0; b < 96; b++) { const s = (Math.round(BEHIND * 10) + b) % 96, one = i ? codexAt(s) : claudeAt(s); if (one.x === site && !one.carry) return b; } });
  const built = .2 + .035 * arrive.filter(b => since >= b).length;
  const order = []; HOUSE.forEach((row, y) => [...row].forEach((mark, x) => mark !== '.' && order.push([y, x])));
  order.sort((a, b) => b[0] - a[0] || a[1] - b[1]);
  const stands = new Set(order.slice(0, Math.round(BRICKS * built)).map(([y, x]) => y * 100 + x));
  put(HOUSE, house, top, ink, false, (x, y) => stands.has(y * 100 + x));
  for (const pile of [site - 29 - 5, site - 44 - 5]) for (const [dx, dy] of pile === site - 34 ? [[6, 0]] : [[0, 0], [6, 0], [3, 4]]) put(BLOCK, pile - 12 + dx, top - dy, ink);

  for (const [one, colour] of [[codex, ink], [claude, [232, 130, 96]]]) {
    put(AGENT[one.x & 1], one.x - 4, top, colour, one.dir < 0);
    if (one.carry) put(BLOCK, one.x - 2, top - 7, ink);
  }
  // The walker never turns round: you meet them further back once the phone is down.
  const pace = Math.floor(beat / 2), x = 118 + Math.max(0, Math.floor(((beat - SEEN * 10 + 96) % 96 - (t >= BEHIND && t < SEEN ? 96 : 0)) / 2)), behind = x - 15;
  put(TROT[pace & 1], behind - 5, hill(behind), ink, false);
  put(WALK[pace % 4], x - 3, hill(x), ink, false);
  gl.activeTexture(gl.TEXTURE1); gl.texSubImage2D(gl.TEXTURE_2D, 0, 0, 0, COLS, ROWS, gl.RGBA, gl.UNSIGNED_BYTE, cells);
};

const scenery = t => {
  const now = Math.floor(t * 20 + 1e-6) / 20;
  cast(t);
  gl.bindFramebuffer(gl.FRAMEBUFFER, target); gl.viewport(0, 0, COLS, ROWS); land.use();
  land.set({ time: now + 40 }); gl.drawArrays(gl.TRIANGLES, 0, 3);
  // The wind never repeats, so it is eased into the wind from one loop earlier.
  const mix = clamp((now - DOWN) / (LONG - DOWN));
  if (mix) { gl.enable(gl.BLEND); gl.blendColor(0, 0, 0, mix * mix * (3 - 2 * mix)); gl.blendFunc(gl.CONSTANT_ALPHA, gl.ONE_MINUS_CONSTANT_ALPHA); land.set({ time: now + 40 - LONG }); gl.drawArrays(gl.TRIANGLES, 0, 3); gl.disable(gl.BLEND); }
  gl.bindFramebuffer(gl.FRAMEBUFFER, null); gl.viewport(0, 0, W, H); gl.clearColor(0, 0, 0, 0); gl.clear(gl.COLOR_BUFFER_BIT);
  dots.use(); gl.drawArrays(gl.TRIANGLES, 0, 3); gl.finish();
};

const asks = $('[data-asks]'), [working, needs] = asks.querySelector('.state').children, steps = $$('.steps li');
const when = [BEHIND, BEHIND, 7.1, 8.6];
const show = (el, on, scale) => { el.style.opacity = on; if (scale !== undefined) el.style.scale = scale; };
const loaders = document.getAnimations().filter(one => one.animationName === 'loader');
for (const one of loaders) one.pause();

export function render(at) {
  const t = ((at % LONG) + LONG) % LONG;
  scenery(t);
  for (const one of loaders) one.currentTime = t * 1000;
  // The row that asks: one state at a time, each arriving as it does in the app.
  const waits = t >= ASKS && t < WORKS, came = ease((t - (waits ? ASKS : WORKS)) / .22), settled = !waits && t < ASKS ? 1 : came;
  needs.hidden = !waits; working.hidden = waits;
  show(needs, came, .7 + .3 * came); show(working, settled, .7 + .3 * settled);
  asks.style.color = waits ? 'var(--ink)' : '';

  const since = (t - BEHIND + LONG) % LONG;
  for (const [i, step] of steps.entries()) { const on = ease((since - (when[i] - BEHIND)) / .3); step.style.opacity = on; step.style.translate = `0 ${12 * (1 - on)}px`; }

  const phone = $('.phone'), up = t < DOWN ? spring(t - UP) : 1 - spring(t - DOWN), rest = H - 13 - phone.offsetHeight;
  phone.style.translate = `0 ${H + 4 + (rest - H - 4) * up}px`; phone.style.visibility = up > .001 ? 'visible' : 'hidden';
  // The ring the home page draws around the button to press, once, and then the press.
  const r = (t - RING) / .9, ring = r <= 0 || r >= 1 ? 0 : r < .3 ? r / .3 : 1 - (r - .3) / .7;
  show($('.ring'), ring, r < .3 ? .96 + .04 * ease(r / .3) : 1 + .08 * ease((r - .3) / .7));
  const down = ease((t - PRESS) / .1) - ease((t - WORKS) / .14);
  $('.press').style.scale = 1 - .06 * down; $('.press').style.filter = `brightness(${1 - .18 * down})`;
  const gone = ease((t - WORKS - .06) / .3);
  show($('.card'), 1 - gone); $('.card').style.translate = `0 ${14 * gone}px`;
  show($('.next-composer'), gone); show($('.screen .who'), ease((t - WORKS - .2) / .3)); show($('.blank'), t > WORKS ? 1 : 0);
}
await Promise.all([...document.images].map(image => image.decode()));
render(Number(new URLSearchParams(location.search).get('t') ?? 0));
Object.assign(window, { render, LONG, ready: true });
// Open the page with ?play to watch it at full speed.
if (new URLSearchParams(location.search).has('play')) { const play = now => { render(now / 1000); requestAnimationFrame(play); }; requestAnimationFrame(play); }
