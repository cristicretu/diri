// Draws the share video (og/video/) frame by frame in headless Chrome and encodes it to assets/share.mp4.
// Usage: npm run og:video   or, to save only some moments as PNGs:   npm run og:video -- --frames 0,3.2,4.8 --out dir
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createReadStream } from 'node:fs';
import { mkdir, mkdtemp, rename, rm, stat, writeFile } from 'node:fs/promises';
import http from 'node:http';
import { tmpdir } from 'node:os';
import { dirname, extname, join, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '../..'), FPS = 60;
const chrome = process.env.CHROME || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome', ffmpeg = process.env.FFMPEG || 'ffmpeg';
const option = name => { const i = process.argv.indexOf(`--${name}`); return i < 0 ? null : process.argv[i + 1]; };
const wait = ms => new Promise(done => setTimeout(done, ms));

const types = { '.html': 'text/html; charset=utf-8', '.css': 'text/css', '.js': 'text/javascript', '.svg': 'image/svg+xml', '.webp': 'image/webp' };
const server = http.createServer(async (req, res) => {
  const path = decodeURIComponent(new URL(req.url, 'http://localhost').pathname), file = resolve(root, '.' + path, path.endsWith('/') ? 'index.html' : '');
  if (!file.startsWith(root + sep) || !await stat(file).catch(() => null)) { res.writeHead(404).end(); return; }
  res.writeHead(200, { 'Content-Type': types[extname(file)] || 'application/octet-stream' }); createReadStream(file).pipe(res);
}).listen(0, '127.0.0.1');
await once(server, 'listening');

// One browser with the page ready. ask() runs code in it, picture() returns what it shows.
const open = async () => {
  const profile = await mkdtemp(join(tmpdir(), 'diri-share-'));
  const browser = spawn(chrome, ['--headless=new', '--no-first-run', '--use-angle=metal', '--hide-scrollbars', '--force-color-profile=srgb', '--remote-debugging-port=0', `--user-data-dir=${profile}`, 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] });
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
      const late = setTimeout(() => fail(new Error(`${method} took too long`)), 10000);
      waiting.set(++id, { done: value => { clearTimeout(late); done(value); }, fail: error => { clearTimeout(late); fail(error); } }); socket.send(JSON.stringify({ id, method, params }));
    });
    const ask = async expression => {
      const { result, exceptionDetails } = await send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
      if (exceptionDetails) throw new Error(exceptionDetails.exception?.description);
      return result.value;
    };
    await send('Runtime.enable'); await send('Page.enable');
    await send('Emulation.setDeviceMetricsOverride', { width: 1200, height: 630, deviceScaleFactor: 1, mobile: false });
    await send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: 'dark' }] });
    await send('Page.navigate', { url: `http://127.0.0.1:${server.address().port}/og/video/` });
    for (let i = 0; !await ask('window.ready === true'); i++) { if (i > 100) throw new Error('The page never became ready'); await wait(100); }
    return { ask, close, picture: async () => Buffer.from((await send('Page.captureScreenshot', { format: 'png' })).data, 'base64') };
  } catch (error) { await close(); throw error; }
};

// Some Chrome builds end a headless run after half a minute. A frame depends on nothing but its time,
// so a new browser carries on where the last one stopped.
let page = null;
const draw = async t => {
  for (let tries = 0; ; tries++) {
    try {
      page ??= await open();
      await page.ask(`render(${t}); new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))`);
      return await page.picture();
    } catch (error) {
      await page?.close(); page = null;
      if (tries === 3) throw error;
    }
  }
};

let encoder = null;
try {
  const frames = option('frames');
  if (frames) {
    const out = resolve(option('out') ?? '.'); await mkdir(out, { recursive: true });
    for (const t of frames.split(',')) await writeFile(join(out, `${(+t).toFixed(2).padStart(5, '0')}.png`), await draw(+t));
  } else {
    await draw(0);
    const count = Math.round(await page.ask('LONG') * FPS), out = resolve(root, 'assets/share.mp4'), draft = join(tmpdir(), `diri-share-${process.pid}.mp4`);
    encoder = spawn(ffmpeg, ['-v', 'error', '-y', '-f', 'image2pipe', '-framerate', FPS, '-c:v', 'png', '-i', '-', '-an',
      '-vf', 'scale=out_color_matrix=bt709:out_range=tv:flags=lanczos+accurate_rnd+full_chroma_int,format=yuv420p',
      '-c:v', 'libx264', '-profile:v', 'high', '-preset', 'veryslow', '-tune', 'animation', '-crf', 17, '-g', FPS * 2,
      '-color_primaries', 'bt709', '-color_trc', 'bt709', '-colorspace', 'bt709', '-movflags', '+faststart', draft].map(String), { stdio: ['pipe', 'inherit', 'inherit'] });
    const encoded = new Promise((done, fail) => { encoder.once('error', fail); encoder.once('exit', code => { if (code === 0) done(); else fail(new Error('ffmpeg failed')); }); });
    encoded.catch(() => {}); encoder.stdin.on('error', () => {});
    for (let i = 0; i < count; i++) if (!encoder.stdin.write(await draw(i / FPS))) await Promise.race([once(encoder.stdin, 'drain'), encoded]);
    encoder.stdin.end(); await encoded;
    await rename(draft, out);
    console.log(`assets/share.mp4: ${count} frames, ${((await stat(out)).size / 1e6).toFixed(2)} MB`);
  }
} finally {
  encoder?.kill(); await page?.close(); server.close();
}
