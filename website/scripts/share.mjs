// Films the walk on the home page for people who get a link to diri.sh:
//   npm run og:home    assets/social-card.jpg, one frame of it
//   npm run og:video   assets/share.mp4, a short loop, drawn frame by frame in headless Chrome
//   node scripts/share.mjs --frames 0,3.2,4.8 --out dir    only some moments, as PNGs
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createReadStream } from 'node:fs';
import { mkdir, mkdtemp, readFile, rename, rm, stat, writeFile } from 'node:fs/promises';
import http from 'node:http';
import { tmpdir } from 'node:os';
import { dirname, extname, join, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { inlineIcons } from './inline-icons.mjs';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..'), FPS = 60;
const chrome = process.env.CHROME || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome', ffmpeg = process.env.FFMPEG || 'ffmpeg';
const option = name => { const i = process.argv.indexOf(`--${name}`); return i < 0 ? null : process.argv[i + 1] ?? ''; };
const wait = ms => new Promise(done => setTimeout(done, ms));

// The page with less on it: the words are read at a glance, at the size of a message.
const dress = `<style>
  html { overflow: hidden; scroll-snap-type: none !important; }
  .site-header, .pause, .words p, .intro-actions { display: none !important; }
  .motion .words { top: 40px !important; } .motion .stop:is([data-stop="line"], [data-stop="phone"]) .words { top: 240px !important; }
  .home.home .film h1 { font-size: 69px; } .home .film h2 { font-size: 60px; }
  .last { position: fixed; inset: 0; z-index: 9; width: 100%; opacity: 0; }
</style>`;
// [second, stop] and, for the recordings, [stop, the second it starts at, the moment in the recording].
const ROUTE = [[0, 0], [2.6, 0], [4.2, 1], [8.2, 1], [11.4, 4], [14.2, 4], [16.6, 6], [18.4, 6], [20.2, 7], [22.2, 7]], LONG = 22.6, CUTS = { 1: [0, 4.2], 2: [8.6, 2], 3: [9.2, 3], 4: [10, .4], 5: [14.4, 3] };
const CARD = 1.9;

const types = { '.html': 'text/html; charset=utf-8', '.css': 'text/css', '.js': 'text/javascript', '.svg': 'image/svg+xml', '.webp': 'image/webp', '.mp4': 'video/mp4' };
const server = http.createServer(async (req, res) => {
  const path = decodeURIComponent(new URL(req.url, 'http://localhost').pathname), file = resolve(root, '.' + path, path.endsWith('/') ? 'index.html' : ''), info = file.startsWith(root + sep) && await stat(file).catch(() => null), type = types[extname(file)] || 'application/octet-stream';
  if (!info) { res.writeHead(404).end(); return; }
  if (/html|css$/.test(type)) { res.writeHead(200, { 'Content-Type': type }).end((await inlineIcons(await readFile(file, 'utf8'))).replace('</head>', `${dress}</head>`)); return; }
  const part = /bytes=(\d+)-(\d*)/.exec(req.headers.range ?? ''), start = part ? +part[1] : 0, end = part?.[2] ? +part[2] : info.size - 1;
  res.writeHead(part ? 206 : 200, { 'Content-Type': type, 'Accept-Ranges': 'bytes', 'Content-Length': end - start + 1, ...(part && { 'Content-Range': `bytes ${start}-${end}/${info.size}` }) }); createReadStream(file, { start, end }).pipe(res);
}).listen(0, '127.0.0.1');
await once(server, 'listening');

// The walk stops following the clock and the scroll, and goes where it is told.
const setup = `(async () => {
  const w = window.walk; w.wake = () => {}; w.seen = false; w.p = 0; w.size(); await document.fonts.ready;
  for (const s of w.stops) { w.load(s); s.built = 0; } w.play(null);
  const videos = w.stops.filter(s => s.video);
  await Promise.all(videos.map(s => s.video.readyState > 3 || new Promise(done => s.video.addEventListener('canplaythrough', done, { once: true }))));
  await Promise.all([...document.images].map(i => { i.loading = 'eager'; return i.decode().catch(() => {}); }));
  const phone = document.querySelectorAll('.phone :is(.one, .two, .tap)'), ROUTE = ${JSON.stringify(ROUTE)}, CUTS = ${JSON.stringify(CUTS)};
  w.target = () => w.to;
  window.render = async t => {
    const i = Math.max(0, ROUTE.findLastIndex(r => r[0] <= t)), a = ROUTE[i], b = ROUTE[i + 1] ?? a, k = b === a ? 0 : (t - a[0]) / (b[0] - a[0]);
    // A stretch over several stops is one long glide.
    const g = b[1] - a[1] > 1 ? (k * k * (3 - 2 * k)) : k; w.p = a[1] + (b[1] - a[1]) * g; w.to = a[1] === b[1] ? w.p : -1; w.time = 40 + t; w.beat = Math.floor(t * 10);
    await Promise.all(videos.map((s, n) => { const [from, at] = CUTS[w.stops.indexOf(s)], to = Math.min(s.video.duration - .05, Math.max(at, at + t - from)); s.built = Math.max(to / s.video.duration / .82, t > 18.4 ? (t - 18.4) / 1.6 : 0); if (Math.abs(s.video.currentTime - to) < .004) return; return new Promise(done => { s.video.addEventListener('seeked', done, { once: true }); s.video.currentTime = to; }); }));
    for (const el of phone) for (const m of el.getAnimations()) { m.pause(); m.currentTime = Math.max(0, t - 15.2) * 1000; }
    w.draw(); const last = document.querySelector('.last'); if (last) last.style.opacity = Math.max(0, Math.min(1, (t - ${LONG - .5}) / .5));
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
    await send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: 'dark' }, { name: 'prefers-reduced-motion', value: 'no-preference' }] });
    await send('Page.navigate', { url: `http://127.0.0.1:${server.address().port}/` });
    for (let i = 0; !await ask('!!window.walk && document.readyState === "complete"').catch(() => false); i++) { if (i > 100) throw new Error('The page never became ready'); await wait(100); }
    await ask(setup);
    const picture = async () => Buffer.from((await send('Page.captureScreenshot', { format: 'png' })).data, 'base64');
    if (!first) { await ask('render(0)'); first = (await picture()).toString('base64'); }
    await ask(`(async () => { const i = new Image(); i.className = 'last'; i.src = 'data:image/png;base64,${first}'; await i.decode(); document.body.append(i); })()`);
    return { ask, close, picture };
  } catch (error) { await close(); throw error; }
};

// Some Chrome builds end a headless run after half a minute. A frame depends on nothing but its time,
// so a new browser carries on where the last one stopped.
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
    // Four browsers draw a quarter each, and the frames go to the encoder in order.
    const count = Math.round(LONG * FPS), out = resolve(root, 'assets/share.mp4'), dir = await mkdtemp(join(tmpdir(), 'diri-share-frames-')), draft = join(dir, 'share.mp4');
    try {
      await writeFile(join(dir, '00000.png'), await cameras[0].draw(0)); for (let i = 1; i < 4; i++) cameras.push(camera());
      await Promise.all(cameras.map(async (one, n) => { for (let i = Math.floor(count * n / 4); i < Math.floor(count * (n + 1) / 4); i++) await writeFile(join(dir, `${String(i).padStart(5, '0')}.png`), await one.draw(i / FPS)); }));
      encoder = spawn(ffmpeg, ['-v', 'error', '-y', '-framerate', FPS, '-i', join(dir, '%05d.png'), '-an',
        '-vf', 'scale=out_color_matrix=bt709:out_range=tv:flags=lanczos+accurate_rnd+full_chroma_int,format=yuv420p',
        '-c:v', 'libx264', '-profile:v', 'high', '-preset', 'veryslow', '-tune', 'animation', '-crf', 26, '-g', FPS * 2,
        '-color_primaries', 'bt709', '-color_trc', 'bt709', '-colorspace', 'bt709', '-movflags', '+faststart', draft].map(String), { stdio: ['ignore', 'inherit', 'inherit'] });
      const [code] = await once(encoder, 'exit'); if (code) throw new Error('ffmpeg failed');
      await rename(draft, out); console.log(`assets/share.mp4: ${count} frames, ${((await stat(out)).size / 1e6).toFixed(2)} MB`);
    } finally { await rm(dir, { recursive: true, force: true }); }
  }
} finally {
  encoder?.kill(); await Promise.all(cameras.map(one => one.close())); server.close();
}
