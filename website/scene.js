// The outdoors on the home page, drawn with the dots Diri opens with. Little agents build a house
// down the page while someone walks the dog. Without WebGL the page is simply plain.

// Pictures, one character per dot, facing right. The letters other than # take a colour of their own.
const WALK = [
  ['...##..', '...###.', '...##..', '..###..', '.#####.', '.####.#', '#.###..', '..###..', '..###..', '..####.', '.##.##.', '.#...#.', '##...#.', '#....##'],
  ['...##..', '...###.', '...##..', '..###..', '..####.', '..####.', '..###.#', '..###..', '..###..', '..###..', '..#.##.', '.##.#..', '.#..##.', '.......'],
  ['...##..', '...###.', '...##..', '..###..', '..####.', '..####.', '..#.##.', '..###..', '..###..', '..###..', '..###..', '..#.#..', '..##.#.', '..##...'],
  ['...##..', '...###.', '...##..', '..###..', '..####.', '.#####.', '.####..', '..###..', '..###..', '..###..', '..###..', '..#.#..', '.##.##.', '....#..'],
];
const CHECK = ['..##....', '..###...', '..###...', '.###....', '.####..p', '.#####.p', '.##..##p', '.###....', '.###....', '.###....', '.#.#....', '.#.#....', '.#.#....', '.##.##..'];
const TROT = [
  ['........#..', '#.......###', '.#.....####', '.########..', '..#######..', '..##...##..', '.#......#..', '#........#.'],
  ['........#..', '.#......###', '.#.....####', '.########..', '..#######..', '..##...##..', '...#..#....', '...#..#....'],
];
const SIT = ['......#...', '......###.', '......####', '.....###..', '....####..', '#..#####..', '#.######..', '.######.#.'];
const AGENT = [
  ['.#######.', '.###.#.#.', '.#######.', '#########', '.#######.', '..#...#..'],
  ['.#######.', '.###.#.#.', '.#######.', '#########', '.#######.', '...#.#...'],
];
const BLOCK = ['bbbbb', 'bbbbb', 'bbbbb'];
const ASKING = ['aa', 'aa', 'aa', '..', 'aa'];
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
const BRICKS = HOUSE.join('').replace(/\./g, '').length;

// What happens where. x is a share of the width; built is how much of the house stands, from and to.
const SCENES = {
  dusk: { agents: 2, built: [.12, .3] },
  ask: { agents: 3, built: [.2, .55], pile: .07, house: .34, west: .52, east: .57, start: .54, bare: true, seed: 2.2, asks: true },
  build: { cell: 8, agents: 3, pace: .1, built: [.3, 1], pile: .12, house: .56, west: .78, start: .9, bare: true, seed: 5.1 },
  night: { agents: 3, built: [1, 1], pile: .3, house: .17, west: .42, start: .6, seed: 4 },
};

// Works out one colour and one size per dot, into a texture with a pixel for each dot.
const LAND = `precision highp float;
uniform vec2 size; uniform float cell, horizon, time, night, light, rise, bare, seed; uniform vec2 text; uniform float end;
float hash(vec2 p) { p = fract(p * vec2(123.34, 456.21)); p += dot(p, p + 45.32); return fract(p.x * p.y); }
float noise(vec2 p) { vec2 i = floor(p), f = fract(p); f = f * f * (3. - 2. * f);
  return mix(mix(hash(i), hash(i + vec2(1, 0)), f.x), mix(hash(i + vec2(0, 1)), hash(i + vec2(1, 1)), f.x), f.y); }
float fbm(vec2 p) { return noise(p) * .55 + noise(p * 2.1 + 7.) * .3 + noise(p * 4.3 + 3.) * .15; }
float up(float x) { return smoothstep(.3, .95, x / size.x) * rise; }
float far(float x) { return horizon - 20. - up(x) * .95 - 70. * fbm(vec2(x * .0065 + night * 9., 1.)) ; }
float mid(float x) { return horizon - 4. - up(x) * .55 - 34. * (.5 + .3 * sin(x * .0061 + seed) + .2 * sin(x * .0137 + seed * 2.)); }
float near(float x) { return horizon + 58. - up(x) * .12 - 30. * noise(vec2(x * .0035 + 11., 9.)); }
void main() {
  vec2 id = floor(gl_FragCoord.xy), p = (id + .5) * cell;
  vec3 gold = mix(vec3(.98, .80, .66), vec3(.95, .52, .28), light), rose = mix(vec3(.87, .56, .55), vec3(.86, .42, .45), light);
  vec3 plum = mix(vec3(.50, .41, .60), vec3(.55, .45, .70), light), blue = mix(vec3(.55, .65, .84), vec3(.42, .52, .78), light);
  vec2 sun = vec2(size.x * .84, far(size.x * .84) - mix(26., 150., night));
  float d = length(p - sun), R = mix(62., 30., night);
  float fy = far(p.x), my = mid(p.x), ny = near(p.x), v = 0.; vec3 c = rose;
  if (p.y < fy) {
    float low = exp((p.y - fy) / 120.);
    v = exp(-max(d - R, 0.) / mix(150., 90., night)) * mix(.62, .22, night) + low * .14;
    float cloud = smoothstep(.52, .75, fbm(vec2(p.x * .0042 - time * .006, p.y * .028)));
    v += cloud * .30 * exp(-d / 420.) * (1. - night * .6);
    c = mix(mix(plum, rose, low), gold, exp(-d / 190.));
    c = mix(c, blue, night * .75);
    if (d < R) { v = .96; c = mix(gold, mix(vec3(1), plum, light), night * .6); }
    float s = fract(sin(dot(id, vec2(12.9898, 78.233))) * 43758.5453);
    if (night > .5 && s > .988 && d > R + 12.) { v = max(v, .35 + .3 * sin(time * 1.3 + s * 900.)); c = mix(vec3(.9), plum, light); }
  } else if (p.y < my) {
    float e = p.y - fy; v = .13 + .42 * exp(-e / 16.) * exp(-abs(p.x - sun.x) / 420.) + .05 * noise(p * .04);
    c = mix(plum, rose, exp(-abs(p.x - sun.x) / 260.) * .8); c = mix(c, blue, night * .5);
  } else {
    float f = step(0., p.y - ny), top = mix(my, ny, f), e = p.y - top;
    float wind = fbm(vec2(p.x * .009 - time * .22, p.y * .034 + f * 4.));
    v = .12 + .12 * f + .42 * smoothstep(.42, .78, wind) + .34 * exp(-e / 9.);
    c = mix(mix(rose, gold, smoothstep(.5, .85, wind) * .7 * exp(-abs(p.x - sun.x) / 700.)), plum, smoothstep(0., 260., p.y - my) * .75);
    c = mix(c, blue, night * .45);
  }
  v *= smoothstep(0., 90., p.y) * (1. - smoothstep(size.y - end, size.y, p.y));
  // The words keep a clear sky: text is their right and bottom edge.
  v *= max(smoothstep(text.x - 60., text.x + 260., p.x), smoothstep(text.y, text.y + 60., p.y));
  if (bare > .5) v *= step(my, p.y) * (1. - smoothstep(horizon - 6., size.y - 6., p.y));
  gl_FragColor = vec4(c, sqrt(clamp(v, 0., 1.)));
}`;
// Draws the dots themselves, with the cast on top and a clear edge around each of them.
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
const still = matchMedia('(prefers-reduced-motion: reduce)'), pale = matchMedia('(prefers-color-scheme: light)');

for (const canvas of document.querySelectorAll('canvas[data-scene]')) start(canvas, canvas.dataset.scene, SCENES[canvas.dataset.scene]);

function start(canvas, name, scene) {
  const gl = canvas.getContext('webgl', { alpha: true, antialias: false, powerPreference: 'low-power' });
  if (!gl) { canvas.hidden = true; return; }
  const build = source => {
    const program = gl.createProgram();
    for (const [type, code] of [[gl.VERTEX_SHADER, 'attribute vec2 p; void main() { gl_Position = vec4(p, 0, 1); }'], [gl.FRAGMENT_SHADER, source]]) {
      const shader = gl.createShader(type);
      gl.shaderSource(shader, code); gl.compileShader(shader); gl.attachShader(program, shader);
    }
    gl.bindAttribLocation(program, 0, 'p'); gl.linkProgram(program);
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) return null;
    const at = name => at[name] ??= gl.getUniformLocation(program, name);
    return { use: () => gl.useProgram(program), at, set: values => { for (const [name, v] of Object.entries(values)) gl[`uniform${[v].flat().length}f`](at(name), ...[v].flat()); } };
  };
  const land = build(LAND), dots = build(DOTS);
  if (!land || !dots) { canvas.hidden = true; return; }
  gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 3, -1, -1, 3]), gl.STATIC_DRAW);
  gl.enableVertexAttribArray(0); gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);
  const texture = unit => {
    const made = gl.createTexture();
    gl.activeTexture(gl.TEXTURE0 + unit); gl.bindTexture(gl.TEXTURE_2D, made);
    for (const [key, value] of [[gl.TEXTURE_MIN_FILTER, gl.NEAREST], [gl.TEXTURE_MAG_FILTER, gl.NEAREST], [gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE], [gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE]]) gl.texParameteri(gl.TEXTURE_2D, key, value);
    return made;
  };
  const ground = texture(0), target = gl.createFramebuffer();
  texture(1);
  dots.use(); gl.uniform1i(dots.at('land'), 0); gl.uniform1i(dots.at('actors'), 1);

  const hero = name === 'dusk', night = name === 'night', seed = scene.seed ?? 1.3, stage = document.querySelector('.stage');
  const labels = canvas.nextElementSibling?.matches('.labels') ? [...canvas.nextElementSibling.children] : [];
  let w = 0, h = 0, cell = 5, cols = 1, rows = 1, horizon = 0, rise = 0, cells = new Uint8Array(4);
  let visible = true, frame = 0, last = 0, stepped = 0, beat = 0;
  let pile = 0, house = 0, west = 0, built = scene.built[0], waiting = true, crew = null, walker = null, asking = null;

  // The middle hill, the same curve as mid() above, as a row of dots.
  const hill = col => {
    const x = (col + .5) * cell, t = Math.min(1, Math.max(0, (x / w - .3) / .65));
    return Math.floor((horizon - 4 - t * t * (3 - 2 * t) * rise * .55 - 34 * (.5 + .3 * Math.sin(x * .0061 + seed) + .2 * Math.sin(x * .0137 + seed * 2))) / cell);
  };
  // In the first scene the agents work on the Mac, along the top of its window.
  const floor = col => hero ? Math.floor(horizon / cell) : hill(col);

  const size = () => {
    const box = canvas.getBoundingClientRect(), dpr = Math.min(devicePixelRatio || 1, 2);
    if (!box.width) return;
    w = box.width; h = box.height; cell = w < 700 ? 4 : scene.cell ?? 5;
    canvas.width = Math.round(w * dpr); canvas.height = Math.round(h * dpr);
    cols = Math.ceil(w / cell); rows = Math.ceil(h / cell); cells = new Uint8Array(cols * rows * 4);
    gl.activeTexture(gl.TEXTURE1); gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, cols, rows, 0, gl.RGBA, gl.UNSIGNED_BYTE, cells);
    gl.activeTexture(gl.TEXTURE0); gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, cols, rows, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
    gl.bindFramebuffer(gl.FRAMEBUFFER, target);
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, ground, 0);

    const words = [...canvas.parentElement.querySelectorAll('.intro > p, .intro-actions > *')].map(el => el.getBoundingClientRect());
    const right = Math.max(...words.map(r => r.right), box.left - 999) - box.left, bottom = Math.max(...words.map(r => r.bottom), box.top - 999) - box.top;
    horizon = hero ? stage.getBoundingClientRect().top - box.top : h * (night ? .62 : .72);
    rise = scene.bare ? 0 : w < 700 ? 40 : hero ? 130 : 60;
    // Beside the words the house goes up just past them; below them it has the whole width.
    const beside = hero && horizon - bottom < 150;
    pile = Math.round((hero ? stage.getBoundingClientRect().left - box.left + 20 : w * scene.pile) / cell);
    house = Math.round((hero ? (beside ? right - 90 : w * .34) : w * (w < 700 ? Math.min(scene.house, .42) : scene.house)) / cell);
    pile = night ? Math.max(pile, house + 30) : Math.max(pile, 14);
    west = hero ? (beside ? Math.max(house + 46, w * .6 / cell) : house + 46) : Math.max(w * scene.west / cell, night ? pile + 14 * (w < 700 ? 1 : 2) + 26 : house + 39);
    const start = scene.asks && w >= 700 && w < 1000 ? scene.start - .08 : scene.start;
    if (start !== scene.start) west = w * (start - .02) / cell;
    walker ??= { x: hero ? Math.max(w * .73 / cell, west) : w * start / cell, dir: 1, pace: 0 };
    walker.x = Math.max(walker.x, west);
    crew ??= Array.from({ length: Math.min(scene.agents, w < 700 ? 2 : 3) }, (_, i) => {
      const x = built >= 1 ? pile + i * 14 : Math.round(pile + (house - pile) * (.2 + i * (w < 700 ? .45 : .6 / scene.agents)));
      return { x, dir: 1, carry: built < 1, kind: i, asked: false };
    });
    if (scene.asks && !asking) asking = { who: crew[1] };
    if (scene.east && w < 700) walker.x = Math.max(walker.x, cols - 26);

    land.use();
    land.set({ size: [w, h], cell, horizon, rise, seed, bare: scene.bare ? 1 : 0, end: night ? 60 : hero ? 300 : 1, text: [right, bottom] });
    dots.use(); dots.set({ size: [w, h], grid: [cols, rows], dpr, cell });
    cast(); draw(last);
  };

  // One beat is a tenth of a second.
  const step = () => {
    beat++;
    for (const one of crew) {
      if (built >= 1 && !night) {
        // Done: they put the bricks down and line up beside the house.
        const spot = house - 12 - crew.indexOf(one) * 13;
        one.carry = false; one.idle = one.x === spot; one.dir = one.x > spot ? -1 : 1;
        if (!one.idle) one.x += one.dir;
        continue;
      }
      if (built >= 1 || asking?.who === one || beat < (one.rest ?? 0)) continue;
      one.x += one.dir;
      if (one.dir > 0 && one.x >= house - 6) { one.dir = -1; one.carry = false; one.rest = beat + 4; built = Math.min(scene.built[1], built + (scene.pace ?? .035)); }
      if (one.dir < 0 && one.x <= pile + 5) { one.dir = 1; one.carry = true; one.rest = beat + 4; }
      // Whoever has the question stands still until the phone on the page is answered (home.js).
      if (scene.asks && waiting && !asking && one.carry && one.x > pile + 12 && one.x < house - 16) asking = { who: one };
    }
    if (asking?.answered && beat - asking.answered > 14) asking = null;
    if (!asking && beat % 2) {
      walker.pace = (walker.pace + 1) % 4; walker.x += walker.dir;
      if (walker.x > (scene.east ? Math.max(west + 8, w * (w < 1000 ? .48 : scene.east) / cell) : cols + 24)) walker.dir = -1;
      if (walker.x < west) walker.dir = 1;
    }
  };

  const cast = () => {
    cells.fill(0);
    const light = pale.matches, ink = light ? [18, 18, 20] : [255, 255, 255], answered = asking?.answered;
    const colours = {
      b: light ? [214, 108, 112] : [222, 148, 140], r: light ? [140, 112, 180] : [146, 122, 176], a: light ? [217, 119, 6] : [251, 191, 36],
      w: built >= 1 ? (light ? [240, 150, 60] : [255, 214, 140]) : light ? [190, 180, 210] : [70, 62, 84], p: answered ? [52, 199, 89] : light ? [217, 119, 6] : [251, 191, 36],
    };
    const put = (art, left, bottom, colour, flip, keep = () => true) => {
      const high = art.length, wide = art[0].length, on = [];
      for (let y = 0; y < high; y++) for (let x = 0; x < wide; x++) {
        const mark = art[y][flip ? wide - 1 - x : x];
        if (mark !== '.' && keep(x, y)) on.push([Math.round(left) + x, bottom - high + 1 + y, mark === '#' ? colour : colours[mark]]);
      }
      const at = (x, y) => x < 0 || y < 0 || x >= cols || y >= rows ? -1 : (y * cols + x) * 4;
      for (const [x, y] of on) for (let dy = -1; dy < 2; dy++) for (let dx = -1; dx < 2; dx++) { const i = at(x + dx, y + dy); if (i >= 0) { cells[i + 3] = 128; } }
      for (const [x, y, c] of on) { const i = at(x, y); if (i >= 0) { cells.set(c, i); cells[i + 3] = 255; } }
    };
    // The house goes up row by row from the ground.
    const order = []; HOUSE.forEach((row, y) => [...row].forEach((mark, x) => mark !== '.' && order.push([y, x])));
    order.sort((a, b) => b[0] - a[0] || a[1] - b[1]);
    const stands = new Set(order.slice(0, Math.round(BRICKS * built)).map(([y, x]) => y * 100 + x));
    put(HOUSE, house, floor(house + 10) - (hero ? 1 : 0), ink, false, (x, y) => stands.has(y * 100 + x));
    if (built < 1) for (const [dx, dy] of [[0, 0], [6, 0], [3, 4]]) put(BLOCK, pile - 12 + dx, floor(pile - 6) - dy - (hero ? 1 : 0), ink);

    const bodies = [light ? [214, 106, 70] : [232, 130, 96], ink, light ? [58, 110, 220] : [122, 168, 255]];
    for (const one of crew) {
      const y = floor(one.x) - 1, waits = asking?.who === one, moves = !waits && !one.idle && !night;
      put(AGENT[moves ? one.x & 1 : 0], one.x - 4, y, bodies[one.kind], one.dir < 0);
      if (one.carry) put(BLOCK, one.x - 2, y - 7, ink);
      if (waits && !answered) put(ASKING, one.x - 1, y - 11, ink);
      const label = labels[one.kind];
      if (label) { label.style.opacity = 1; label.style.transform = `translate(calc(${(one.x + .5) * cell}px - 50%), ${(y - 9) * cell - 28 - one.kind * 20}px)`; }
    }
    const behind = walker.x - walker.dir * 15;
    if (asking) {
      // They turn to face the house while they answer.
      put(SIT, walker.x + 9, hill(Math.round(walker.x + 13)), ink, true);
      put(CHECK, walker.x - 4, hill(Math.round(walker.x)), ink, true);
    } else {
      put(TROT[walker.pace & 1], behind - 5, hill(Math.round(behind)), ink, walker.dir < 0);
      put(WALK[walker.pace], walker.x - 3, hill(Math.round(walker.x)), ink, walker.dir < 0);
    }
    gl.activeTexture(gl.TEXTURE1); gl.texSubImage2D(gl.TEXTURE_2D, 0, 0, 0, cols, rows, gl.RGBA, gl.UNSIGNED_BYTE, cells);
  };
  const draw = now => {
    const light = pale.matches ? 1 : 0;
    gl.bindFramebuffer(gl.FRAMEBUFFER, target); gl.viewport(0, 0, cols, rows);
    land.use(); land.set({ light, night: night && !light ? 1 : 0, time: now / 1000 + 40 });
    gl.drawArrays(gl.TRIANGLES, 0, 3);
    gl.bindFramebuffer(gl.FRAMEBUFFER, null); gl.viewport(0, 0, canvas.width, canvas.height);
    dots.use(); dots.set({ light });
    gl.drawArrays(gl.TRIANGLES, 0, 3);
  };
  document.addEventListener('diri:phone', event => { waiting = event.detail; if (!waiting && asking) asking.answered = beat || 1; });
  const tick = now => {
    frame = visible && !still.matches && !document.hidden ? requestAnimationFrame(tick) : 0;
    if (now - last < 48 || !crew) return;
    if (now - stepped > 98) { stepped = now; step(); cast(); }
    last = now; draw(now);
  };
  const wake = () => { if (!frame && visible && !still.matches) frame = requestAnimationFrame(tick); };
  const resized = new ResizeObserver(size);
  for (const el of [canvas, ...canvas.parentElement.querySelectorAll('.intro > *, .intro-actions > *')]) resized.observe(el);
  new IntersectionObserver(([entry]) => { visible = entry.isIntersecting; wake(); }).observe(canvas);
  document.addEventListener('visibilitychange', wake);
  still.addEventListener('change', wake);
  pale.addEventListener('change', () => { cast(); draw(last); });
  size(); wake();
}
