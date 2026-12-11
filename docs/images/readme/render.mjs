// Draws the README's pictures from the website, so they match it and the app pictures it uses.
// Run `npm run dev` in website/, then: node docs/images/readme/render.mjs   (needs Chrome and cwebp)
import { spawn, execFileSync } from 'node:child_process';
import { writeFile, mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const base = process.argv[2] ?? 'http://localhost:4177';
const chrome = process.env.CHROME ?? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
const tmp = await mkdtemp(join(tmpdir(), 'diri-readme-'));
const wait = ms => new Promise(done => setTimeout(done, ms));
const card = `html, body { background: none !important; overflow: hidden }
  .site-header, .site-footer { display: none !important } .site-wrap { max-width: none; padding: 0 }
  .card { position: relative; overflow: hidden; width: 1280px; margin: 0 !important; border-radius: 20px; background: var(--bg); isolation: isolate }
  .card::after { content: ''; position: absolute; z-index: 9; inset: 0; border-radius: 20px; box-shadow: inset 0 0 0 1px var(--line-strong) }`;

const pictures = {
  // The top of the home page without its buttons.
  hero: { height: 800, only: '.outdoors', css: `
    .card { height: 800px } .card .scene { top: 0; width: 1280px; height: 100% }
    .intro { padding: 64px 64px 72px !important } .intro > p, .intro-actions { display: none !important } .intro h1 { font-size: 128px }
    .stage { width: 1152px; margin: 0 64px; padding: 0 }` },
  // The sessions on the Mac and the question on the phone.
  answer: { height: 600, only: '.answer', css: `
    .card { height: 600px; padding: 0 88px 0 64px !important; grid-template: 600px / 600px !important; background: var(--sheet) }
    .answer-copy > p, .phone button { display: none !important } .card h2 { font-size: 72px } .rows { margin-top: 44px !important }
    .row { height: 52px; font-size: 20px } .state { font-size: 18px !important }
    .card .phone { position: absolute !important; right: 88px; bottom: 44px; width: 372px; margin: 0 !important } .phone picture { display: block }` },
  // A terminal beside a chat.
  split: { height: 711, only: null, css: '.card { height: 711px } .card img { display: block; width: 1280px }' },
};

for (const theme of ['dark', 'light']) {
  const browser = spawn(chrome, ['--headless=new', '--no-first-run', '--use-angle=metal', '--hide-scrollbars', `--blink-settings=preferredColorScheme=${theme === 'light' ? 1 : 0}`, '--remote-debugging-port=0', `--user-data-dir=${join(tmp, theme)}`, 'about:blank']);
  const address = await new Promise(ok => browser.stderr.on('data', text => { const found = /ws:\S+/.exec(text); if (found) ok(found[0]); }));
  const tabs = await (await fetch(address.replace('ws', 'http').replace(/\/devtools.*/, '/json'))).json();
  const socket = new WebSocket(tabs.find(tab => tab.type === 'page').webSocketDebuggerUrl);
  await new Promise(ok => { socket.onopen = ok; });
  let id = 0; const pending = {};
  socket.onmessage = event => { const message = JSON.parse(event.data); pending[message.id]?.(message.result); };
  const send = (method, params = {}) => new Promise(ok => { pending[++id] = ok; socket.send(JSON.stringify({ id, method, params })); });
  await send('Emulation.setDeviceMetricsOverride', { width: 1280, height: 1000, deviceScaleFactor: 2, mobile: false });
  await send('Emulation.setDefaultBackgroundColorOverride', { color: { r: 0, g: 0, b: 0, a: 0 } });
  for (const [name, { height, only, css }] of Object.entries(pictures)) {
    await send('Page.navigate', { url: `${base}/` });
    await wait(1800);
    const { exceptionDetails } = await send('Runtime.evaluate', { awaitPromise: true, expression: `(async () => {
      const main = document.querySelector('main'); let card = ${only ? `document.querySelector('${only}')` : 'null'};
      if (!card) { card = document.createElement('div'); card.innerHTML = '<img src="/assets/docs/split-${theme}-3x.webp">'; }
      card.classList.add('card');
      main.replaceChildren(card);
      document.head.insertAdjacentHTML('beforeend', '<style>' + ${JSON.stringify(card + css)} + '</style>');
      for (const image of card.querySelectorAll('img')) { image.loading = 'eager'; image.sizes = '1280px'; }
      dispatchEvent(new Event('resize'));
    })()` });
    if (exceptionDetails) throw new Error(exceptionDetails.exception?.description);
    await wait(2500);
    const png = join(tmp, `${name}-${theme}.png`);
    await writeFile(png, Buffer.from((await send('Page.captureScreenshot', { clip: { x: 0, y: 0, width: 1280, height, scale: 1 } })).data, 'base64'));
    execFileSync('cwebp', ['-quiet', '-q', '88', '-sharp_yuv', png, '-o', join(import.meta.dirname, `${name}-${theme}.webp`)]);
  }
  browser.kill();
}
await wait(300);
await rm(tmp, { recursive: true, force: true, maxRetries: 5 });
process.exit();
