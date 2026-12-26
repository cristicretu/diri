// Films the home page for people who get a link to diri.sh:
//   npm run og:home    assets/social-card.jpg, one frame of it
//   npm run og:video   assets/share.mp4, a short loop, drawn frame by frame in headless Chrome
//   node scripts/share.mjs --frames 0,3.2,4.8 --out dir    only some moments, as PNGs
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createReadStream } from 'node:fs';
import { mkdir, mkdtemp, readFile, rename, rm, stat, writeFile } from 'node:fs/promises';
import http from 'node:http';
import { tmpdir } from 'node:os';
import { basename, dirname, extname, join, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { inlineIcons } from './inline-icons.mjs';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..'), FPS = 60;
const chrome = process.env.CHROME || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome', ffmpeg = process.env.FFMPEG || 'ffmpeg';
const option = name => { const i = process.argv.indexOf(`--${name}`); return i < 0 ? null : process.argv[i + 1] ?? ''; };
const wait = ms => new Promise(done => setTimeout(done, ms));

// The page with less on it: the words are read at a glance, at the size of a message.
const dress = `<style>
  .js :is(.get, .install-cmd, .note, .legal, .out, .more p, .small) { display: none !important; }
  .last { position: fixed; inset: 0; z-index: 99; width: 100%; opacity: 0; }
</style>`;
// [second, pane], in the order of index.html; -1 is the wall.
const ROUTE = [[2.4, 0], [4.9, 1], [8, 6], [10.8, 7], [13.6, 9], [16.6, 5], [19, -1]], LONG = 20.6, CARD = 1.2;

const types = { '.html': 'text/html; charset=utf-8', '.css': 'text/css', '.js': 'text/javascript', '.svg': 'image/svg+xml', '.webp': 'image/webp', '.mp4': 'video/mp4' };
// Winding a recording to a moment is slow when only its first frame is whole, so the page gets copies where every frame is.
const copies = await mkdtemp(join(tmpdir(), 'diri-share-clips-')), page = await readFile(resolve(root, 'index.html'), 'utf8');
await Promise.all([...page.matchAll(/src="\/(assets\/clips\/[^"]+\.mp4)"/g)].map(async ([, clip]) => {
  const [code] = await once(spawn(ffmpeg, ['-v', 'error', '-y', '-i', resolve(root, clip), '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '12', '-g', '1', '-movflags', '+faststart', join(copies, basename(clip))], { stdio: ['ignore', 'inherit', 'inherit'] }), 'exit');
  if (code) throw new Error('ffmpeg failed');
}));
const server = http.createServer(async (req, res) => {
  const path = decodeURIComponent(new URL(req.url, 'http://localhost').pathname), clip = path.startsWith('/assets/clips/') && path.endsWith('.mp4'), file = clip ? join(copies, basename(path)) : resolve(root, '.' + path, path.endsWith('/') ? 'index.html' : ''), info = (clip || file.startsWith(root + sep)) && await stat(file).catch(() => null), type = types[extname(file)] || 'application/octet-stream';
  if (!info) { res.writeHead(404).end(); return; }
  if (/html|css$/.test(type)) { res.writeHead(200, { 'Content-Type': type }).end((await inlineIcons(await readFile(file, 'utf8'))).replace('</head>', `${dress}</head>`)); return; }
  const part = /bytes=(\d+)-(\d*)/.exec(req.headers.range ?? ''), start = part ? +part[1] : 0, end = part?.[2] ? +part[2] : info.size - 1;
  res.writeHead(part ? 206 : 200, { 'Content-Type': type, 'Accept-Ranges': 'bytes', 'Content-Length': end - start + 1, ...(part && { 'Content-Range': `bytes ${start}-${end}/${info.size}` }) }); createReadStream(file, { start, end }).pipe(res);
}).listen(0, '127.0.0.1');
await once(server, 'listening');

// The page stops following its own clock and is stepped a sixtieth of a second at a time, always from the start,
// so every browser draws the same frame for the same moment. Its videos become numbers, and are wound to them before a picture.
const setup = `(async () => {
  if (wall.open >= 0 || wall.scroll) throw new Error('The page had already moved'); wall.stop(); await document.fonts.ready;
  const clips = wall.CARDS.filter(c => c.v).map(c => { const real = c.v; c.v = { paused: false, play: async () => {}, pause() {}, currentTime: c.i === 1 ? 5.5 : 2 }; real.pause(); real.preload = 'auto'; real.load(); return [c.v, real, c]; });
  await Promise.all(clips.map(([, v]) => v.readyState > 3 || new Promise(done => v.addEventListener('canplaythrough', done, { once: true }))));
  await Promise.all([...document.images].map(i => { i.loading = 'eager'; return i.decode().catch(() => {}); }));
  wall.CARDS[0].beat = 1; let frame = 0; const route = ${JSON.stringify(ROUTE)}, hero = wall.CARDS[0], rest = [hero.w, hero.h];
  window.render = async t => {
    for (; frame < Math.round(t * 60) || !frame; frame++) {
      for (const [at, pane] of route) if (Math.round(at * 60) === frame) wall.show(pane, pane < 0);
      for (const [clock] of clips) clock.currentTime += 1 / 60; wall.draw(1 / 60);
    }
    // Without its button the first pane has room for bigger words.
    if (!hero.o && hero.w === rest[0] && hero.h === rest[1]) { const z = Math.min((hero.w * .53 - 20) / hero.fw, (hero.h - 64) / hero.fh); hero.fit.style.transform = 'translate(' + (34 - 5 * z) + 'px,' + (hero.h - hero.fh * z) / 2 + 'px) scale(' + z + ')'; }
    await Promise.all(clips.filter(([, , c]) => c.y < innerHeight && c.y + c.h > 0 && (c.o || c.h > innerHeight * .17)).map(([clock, v]) => { const to = Math.round(clock.currentTime % (v.duration - .1) * 1000) / 1000; if (Math.abs(v.currentTime - to) < .004) return; return new Promise(done => { v.addEventListener('seeked', done, { once: true }); v.currentTime = to; }); }));
    const last = document.querySelector('.last'); if (last) last.style.opacity = Math.max(0, Math.min(1, (t - ${LONG - .5}) / .5));
    await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)));
  };
  return true;
})()`;

// One browser with the page ready. ask() runs code in it, picture() returns what it shows.
let first = null;
const open = async () => {
  const profile = await mkdtemp(join(tmpdir(), 'diri-share-'));
  const browser = spawn(chrome, ['--headless=new', '--no-first-run', '--use-angle=metal', '--hide-scrollbars', '--force-color-profile=srgb', '--autoplay-policy=no-user-gesture-required', '--remote-debugging-port=0', `--user-data-dir=${profile}`, 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] });
  const gone = new Promise(done => { browser.once('exit', done); browser.once('error', done); });
  const close = async () => { browser.kill(); const stuck = setTimeout(() => browser.kill('SIGKILL'), 3000); await gone; clearTimeout(stuck); await rm(profile, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 }); };
  try {
    const url = await Promise.race([new Promise(done => browser.stderr.on('data', data => { const found = /ws:\S+/.exec(data); if (found) done(found[0]); })), gone.then(() => { throw new Error(`Could not start ${chrome}`); })]);
    const pages = await (await fetch(`http://${new URL(url).host}/json`)).json();
    const socket = new WebSocket(pages.find(page => page.type === 'page').webSocketDebuggerUrl), waiting = new Map();
    await new Promise((done, fail) => { socket.onopen = done; socket.onerror = () => fail(new Error('Chrome did not answer')); });
    let id = 0;
    socket.onclose = () => { for (const { fail } of waiting.values()) fail(new Error('Chrome went away')); };
    socket.onmessage = event => {
      const message = JSON.parse(event.data), one = waiting.get(message.id);
      if (message.method === 'Runtime.exceptionThrown') console.error(message.params.exceptionDetails.exception?.description);
      if (!one) return;
      waiting.delete(message.id);
      if (message.error) one.fail(new Error(message.error.message)); else one.done(message.result);
    };
    const send = (method, params = {}) => new Promise((done, fail) => {
      if (socket.readyState !== WebSocket.OPEN) { fail(new Error('Chrome went away')); return; }
      const late = setTimeout(() => fail(new Error(`${method} took too long`)), 15000);
      waiting.set(++id, { done: value => { clearTimeout(late); done(value); }, fail: error => { clearTimeout(late); fail(error); } }); socket.send(JSON.stringify({ id, method, params }));
    });
    const ask = async expression => {
      const { result, exceptionDetails } = await send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
      if (exceptionDetails) throw new Error(exceptionDetails.exception?.description);
      return result.value;
    };
    await send('Runtime.enable'); await send('Page.enable');
    await send('Emulation.setDeviceMetricsOverride', { width: 1200, height: 630, deviceScaleFactor: 1, mobile: false });
    await send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-reduced-motion', value: 'no-preference' }] });
    await send('Page.navigate', { url: `http://127.0.0.1:${server.address().port}/` });
    for (let i = 0; !await ask('!!window.wall').catch(() => false); i++) { if (i > 100) throw new Error('The page never became ready'); await wait(100); }
    await ask(setup);
    const picture = async () => Buffer.from((await send('Page.captureScreenshot', { format: 'png' })).data, 'base64');
    if (!first) { await ask('render(0)'); first = (await picture()).toString('base64'); }
    await ask(`(async () => { const i = new Image(); i.className = 'last'; i.src = 'data:image/png;base64,${first}'; await i.decode(); document.body.append(i); })()`);
    return { ask, close, picture };
  } catch (error) { await close(); throw error; }
};

// Some Chrome builds end a headless run after half a minute. A frame depends on nothing but its time,
// so a new browser catches up and carries on.
const camera = () => {
  let page = null;
  return { async draw(t) {
    for (let tries = 0; ; tries++) {
      try { page ??= await open(); await page.ask(`render(${t})`); return await page.picture(); }
      catch (error) { await page?.close(); page = null; if (tries === 3) throw error; }
    }
  }, close: () => page?.close() };
};

const cameras = []; let encoder = null;
try {
  const frames = option('frames'); cameras.push(camera());
  if (frames) {
    const out = resolve(option('out') ?? '.'); await mkdir(out, { recursive: true });
    for (const t of frames.split(',')) await writeFile(join(out, `${(+t).toFixed(2).padStart(5, '0')}.png`), await cameras[0].draw(+t));
  } else if (option('card') !== null) {
    const png = join(tmpdir(), `diri-card-${process.pid}.png`), out = resolve(root, 'assets/social-card.jpg');
    await writeFile(png, await cameras[0].draw(CARD)); await once(spawn('sips', ['-s', 'format', 'jpeg', '-s', 'formatOptions', '84', png, '--out', out], { stdio: 'ignore' }), 'exit'); await rm(png);
    console.log(`assets/social-card.jpg: ${((await stat(out)).size / 1024).toFixed(1)} KB`);
  } else {
    // Four browsers each take the next frame, and the frames go to the encoder in order.
    const count = Math.round(LONG * FPS), out = resolve(root, 'assets/share.mp4'), dir = await mkdtemp(join(tmpdir(), 'diri-share-frames-')), draft = join(dir, 'share.mp4');
    try {
      await writeFile(join(dir, '00000.png'), await cameras[0].draw(0)); for (let i = 1; i < 4; i++) cameras.push(camera());
      let next = 1; await Promise.all(cameras.map(async one => { while (next < count) { const i = next++; await writeFile(join(dir, `${String(i).padStart(5, '0')}.png`), await one.draw(i / FPS)); } }));
      encoder = spawn(ffmpeg, ['-v', 'error', '-y', '-framerate', FPS, '-i', join(dir, '%05d.png'), '-an',
        '-vf', 'scale=out_color_matrix=bt709:out_range=tv:flags=lanczos+accurate_rnd+full_chroma_int,format=yuv420p',
        '-c:v', 'libx264', '-profile:v', 'high', '-preset', 'veryslow', '-tune', 'animation', '-crf', 26, '-g', FPS * 2,
        '-color_primaries', 'bt709', '-color_trc', 'bt709', '-colorspace', 'bt709', '-movflags', '+faststart', draft].map(String), { stdio: ['ignore', 'inherit', 'inherit'] });
      const [code] = await once(encoder, 'exit'); if (code) throw new Error('ffmpeg failed');
      await rename(draft, out); console.log(`assets/share.mp4: ${count} frames, ${((await stat(out)).size / 1e6).toFixed(2)} MB`);
    } finally { await rm(dir, { recursive: true, force: true }); }
  }
} finally {
  encoder?.kill(); await Promise.all(cameras.map(one => one.close())); server.close(); await rm(copies, { recursive: true, force: true });
}
