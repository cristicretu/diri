// The outdoors on the home page: hills drawn with the dots Diri opens with, and someone out
// for a walk while their agents work. Without WebGL the page is simply plain.
// Sprites facing right, one character per dot.
const PERSON = [
  ['...##..', '...###.', '...##..', '..###..', '.#####.', '.####.#', '#.###..', '..###..', '..###..', '..####.', '.##.##.', '.#...#.', '##...#.', '#....##'],
  ['...##..', '...###.', '...##..', '..###..', '..####.', '..####.', '..###.#', '..###..', '..###..', '..###..', '..#.##.', '.##.#..', '.#..##.', '.......'],
  ['...##..', '...###.', '...##..', '..###..', '..###..', '..###..', '..###..', '..###..', '..###..', '..##...', '..##...', '..##...', '..##...', '..###..'],
  ['...##..', '...###.', '...##..', '..###..', '..####.', '.#####.', '.####..', '..###..', '..###..', '..###..', '..###..', '..#.#..', '.##.##.', '....#..'],
];
const DOG = [
  ['........#..', '#.......###', '.#.....####', '.########..', '..#######..', '..##...##..', '.#......#..', '#........#.'],
  ['........#..', '.#......###', '.#.....####', '.########..', '..#######..', '..##...##..', '...#..#....', '...#..#....'],
];
const sprite = (name, frames) => {
  const w = frames[0][0].length, h = frames[0].length;
  const rows = frames.map((art, f) => `if (f == ${f}.) { ${art.map((row, y) => `if (y == ${y}.) r = ${parseInt(row.replace(/#/g, '1').replace(/\./g, '0'), 2)}.;`).join(' ')} }`).join('\n  ');
  return `float ${name}(vec2 c) {
  float x = dir > 0. ? c.x : ${w - 1}. - c.x, y = c.y, f = mod(pace, ${frames.length}.), r = 0.;
  if (x < 0. || x > ${w - 1}. || y < 0. || y > ${h - 1}.) return 0.;
  ${rows}
  return mod(floor(r / exp2(${w - 1}. - x) + .001), 2.);
}`;
};
// Works out one colour and one size per dot, into a texture with a pixel for each dot.
const LAND = `precision highp float;
uniform vec2 size; uniform float cell, horizon, time, night, light, walkX, pace, dir, rise; uniform vec2 text; uniform float end;
float hash(vec2 p) { p = fract(p * vec2(123.34, 456.21)); p += dot(p, p + 45.32); return fract(p.x * p.y); }
float noise(vec2 p) { vec2 i = floor(p), f = fract(p); f = f * f * (3. - 2. * f);
  return mix(mix(hash(i), hash(i + vec2(1, 0)), f.x), mix(hash(i + vec2(0, 1)), hash(i + vec2(1, 1)), f.x), f.y); }
float fbm(vec2 p) { return noise(p) * .55 + noise(p * 2.1 + 7.) * .3 + noise(p * 4.3 + 3.) * .15; }
float up(float x) { return smoothstep(.3, .95, x / size.x) * rise; }
float far(float x) { return horizon - 20. - up(x) * .95 - 70. * fbm(vec2(x * .0065 + night * 9., 1.)) ; }
float mid(float x) { return horizon - 4. - up(x) * .55 - 34. * noise(vec2(x * .0042 + 4. + night * 5., 5.)); }
float near(float x) { return horizon + 58. - up(x) * .12 - 30. * noise(vec2(x * .0035 + 11., 9.)); }
${sprite('person', PERSON)}
${sprite('dog', DOG)}
void main() {
  vec2 id = floor(gl_FragCoord.xy), p = (id + .5) * cell;
  vec3 gold = mix(vec3(.98, .80, .66), vec3(.95, .52, .28), light), rose = mix(vec3(.87, .56, .55), vec3(.86, .42, .45), light);
  vec3 plum = mix(vec3(.50, .41, .60), vec3(.55, .45, .70), light), blue = mix(vec3(.55, .65, .84), vec3(.42, .52, .78), light);
  vec2 sun = vec2(size.x * .80, far(size.x * .80) - mix(26., 150., night));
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
  // They walk on the middle hill, and everything behind them clears by a dot.
  vec2 w = vec2(floor(walkX / cell), floor(mid(walkX) / cell)), q = id - w + vec2(3., 13.);
  float dx = dir > 0. ? -15. : 15.; float gy = floor(mid(walkX + dx * cell) / cell);
  vec2 g = id - vec2(w.x + dx, gy) + vec2(5., 7.);
  float who = max(person(q), dog(g)), by = 0.;
  for (int i = 0; i < 9; i++) { vec2 o = vec2(mod(float(i), 3.) - 1., floor(float(i) / 3.) - 1.); by = max(by, max(person(q + o), dog(g + o))); }
  if (by > 0.) v = 0.;
  if (who > 0.) { v = 1.; c = vec3(light > .5 ? .07 : 1.); }
  gl_FragColor = vec4(c, sqrt(clamp(v, 0., 1.)));
}`;
// Draws the dots themselves.
const DOTS = `precision highp float;
uniform vec2 size, grid; uniform float dpr, cell, light; uniform sampler2D land;
void main() {
  vec2 px = vec2(gl_FragCoord.x, size.y * dpr - gl_FragCoord.y) / dpr, id = floor(px / cell);
  vec4 dot = texture2D(land, (id + .5) / grid);
  float r = cell * .47 * dot.a, a = 1. - smoothstep(r - .5 / dpr, r + .5 / dpr, length(px - (id + .5) * cell));
  a *= smoothstep(0., .3, dot.a) * mix(1., .92, light);
  gl_FragColor = vec4(dot.rgb * a, a);
}`;
const still = matchMedia('(prefers-reduced-motion: reduce)'), pale = matchMedia('(prefers-color-scheme: light)');

for (const canvas of document.querySelectorAll('canvas[data-scene]')) start(canvas);

function start(canvas) {
  const gl = canvas.getContext('webgl', { alpha: true, antialias: false, powerPreference: 'low-power' });
  if (!gl) return;
  const build = source => {
    const program = gl.createProgram();
    for (const [type, code] of [[gl.VERTEX_SHADER, 'attribute vec2 p; void main() { gl_Position = vec4(p, 0, 1); }'], [gl.FRAGMENT_SHADER, source]]) {
      const shader = gl.createShader(type);
      gl.shaderSource(shader, code); gl.compileShader(shader); gl.attachShader(program, shader);
    }
    gl.bindAttribLocation(program, 0, 'p'); gl.linkProgram(program);
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) return null;
    const at = {};
    return { use: () => gl.useProgram(program), set: values => { for (const [name, v] of Object.entries(values)) { at[name] ??= gl.getUniformLocation(program, name); gl[`uniform${[v].flat().length}f`](at[name], ...[v].flat()); } } };
  };
  const land = build(LAND), dots = build(DOTS);
  if (!land || !dots) return;
  gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 3, -1, -1, 3]), gl.STATIC_DRAW);
  gl.enableVertexAttribArray(0); gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);
  gl.bindTexture(gl.TEXTURE_2D, gl.createTexture());
  for (const [key, value] of [[gl.TEXTURE_MIN_FILTER, gl.NEAREST], [gl.TEXTURE_MAG_FILTER, gl.NEAREST], [gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE], [gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE]]) gl.texParameteri(gl.TEXTURE_2D, key, value);
  const target = gl.createFramebuffer();
  const closing = canvas.dataset.scene === 'night', stage = document.querySelector('.stage');
  let w = 0, h = 0, cell = 5, cols = 1, rows = 1, visible = true, frame = 0, last = 0, walk = null, west = 0, dir = 1, pace = 0, strode = 0;

  const size = () => {
    const box = canvas.getBoundingClientRect(), dpr = Math.min(devicePixelRatio || 1, 2);
    w = box.width; h = box.height; cell = w < 700 ? 4 : 5;
    canvas.width = Math.round(w * dpr); canvas.height = Math.round(h * dpr);
    cols = Math.ceil(w / cell); rows = Math.ceil(h / cell);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, cols, rows, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
    gl.bindFramebuffer(gl.FRAMEBUFFER, target);
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, gl.getParameter(gl.TEXTURE_BINDING_2D), 0);
    const words = [...canvas.parentElement.querySelectorAll('.intro > p, .intro-actions > *')].map(el => el.getBoundingClientRect());
    const right = Math.max(...words.map(r => r.right)) - box.left, bottom = Math.max(...words.map(r => r.bottom)) - box.top;
    const horizon = closing ? h * .62 : stage.getBoundingClientRect().top - box.top;
    // The walk turns back before it reaches the words, unless they are well above it.
    west = horizon - bottom > 150 ? w * .2 : Math.max(w * .6, right + 130);
    walk = Math.max(walk ?? w * (closing ? .5 : .73), west);
    land.use();
    land.set({
      size: [w, h], cell, end: closing ? 60 : 300, rise: w < 700 ? 40 : closing ? 60 : 130,
      horizon, text: [right, bottom],
    });
    dots.use(); dots.set({ size: [w, h], grid: [cols, rows], dpr, cell });
    draw(last);
  };
  const draw = now => {
    const light = pale.matches ? 1 : 0;
    gl.bindFramebuffer(gl.FRAMEBUFFER, target); gl.viewport(0, 0, cols, rows);
    land.use(); land.set({ light, night: closing && !light ? 1 : 0, time: now / 1000 + 40, walkX: walk, pace, dir });
    gl.drawArrays(gl.TRIANGLES, 0, 3);
    gl.bindFramebuffer(gl.FRAMEBUFFER, null); gl.viewport(0, 0, canvas.width, canvas.height);
    dots.use(); dots.set({ light });
    gl.drawArrays(gl.TRIANGLES, 0, 3);
  };
  const tick = now => {
    frame = visible && !still.matches && !document.hidden ? requestAnimationFrame(tick) : 0;
    if (now - last < 48) return;
    if (now - strode > 190) {
      strode = now; pace = (pace + 1) % 4; walk += dir * cell;
      if (walk > w + 24 * cell) dir = -1;
      if (walk < west) dir = 1;
    }
    last = now; draw(now);
  };
  const wake = () => { if (!frame && visible && !still.matches) frame = requestAnimationFrame(tick); };
  const resized = new ResizeObserver(size);
  for (const el of [canvas, ...canvas.parentElement.querySelectorAll('.intro > *, .intro-actions > *')]) resized.observe(el);
  new IntersectionObserver(([entry]) => { visible = entry.isIntersecting; wake(); }).observe(canvas);
  document.addEventListener('visibilitychange', wake);
  still.addEventListener('change', wake);
  pale.addEventListener('change', () => draw(last));
  size(); wake();
}
