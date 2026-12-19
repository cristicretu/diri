// Draws the 1200×630 home page share card (assets/social-card.jpg) with headless Chrome
// and `sips`, reading the headline and subhead from index.html so the card stays in sync.
// Usage: npm run og:home
import { execFile } from 'node:child_process';
import { mkdtemp, readFile, rm, stat, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { promisify } from 'node:util';
import { root, esc } from './render.mjs';

const run = promisify(execFile);
const chrome = process.env.CHROME || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';

const index = await readFile(resolve(root, 'index.html'), 'utf8');
const headline = index.match(/<h1 id="page-title">([^<]+)<\/h1>/)?.[1];
const subhead = index.match(/<h1 id="page-title">[^<]+<\/h1>\s*<p>([^<]+)<\/p>/)?.[1];
if (!headline || !subhead) throw new Error('Could not read hero headline and subhead from index.html');

const dataUri = async (rel, mime) => `data:${mime};base64,${(await readFile(resolve(root, rel))).toString('base64')}`;
const [icon, mac, phone] = await Promise.all([
  dataUri('assets/brand/diri.svg', 'image/svg+xml'),
  dataUri('assets/app/mac-hero-dark-2232.webp', 'image/webp'),
  dataUri('assets/app/phone-chat-dark-702.webp', 'image/webp'),
]);

const html = `<!doctype html><meta charset="utf-8"><style>
  * { box-sizing: border-box; margin: 0; }
  html, body { width: 1200px; height: 630px; overflow: hidden; background: #0f0f10; color: #f5f5f7; font-family: -apple-system, BlinkMacSystemFont, "SF Pro Display", "SF Pro Text", sans-serif; -webkit-font-smoothing: antialiased; }
  .head { position: absolute; left: 72px; right: 72px; top: 52px; display: flex; justify-content: space-between; align-items: flex-start; gap: 32px; }
  .copy { max-width: 880px; }
  h1 { font-size: 74px; line-height: 1.02; font-weight: 600; letter-spacing: -.04em; color: #f5f5f7; }
  .sub { margin-top: 14px; font-size: 25px; line-height: 1.35; font-weight: 400; letter-spacing: -.012em; color: #bdbdc2; }
  .site { display: inline-flex; align-items: center; gap: 9px; margin-top: 16px; font-size: 26px; font-weight: 500; letter-spacing: -.015em; color: #8e8e93; white-space: nowrap; }
  .mark { width: 20px; height: 24px; background: currentColor; -webkit-mask: url('${icon}') center / contain no-repeat; }
  .mac { position: absolute; left: 72px; top: 212px; width: 952px; border-radius: 14px; overflow: hidden; box-shadow: 0 0 0 1px rgb(255 255 255 / .17), 0 32px 80px -24px rgb(0 0 0 / .85); background: #161617; }
  .mac img { display: block; width: 100%; height: auto; }
  .phone { position: absolute; right: 58px; top: 252px; width: 232px; padding: 6px; border-radius: 36px; background: #000; box-shadow: 0 0 0 1px rgb(255 255 255 / .17), 0 30px 80px -20px rgb(0 0 0 / .9); }
  .phone img { display: block; width: 100%; height: auto; border-radius: 30px; background: #161617; }
</style>
<div class="head">
  <div class="copy">
    <h1>${esc(headline)}</h1>
    <p class="sub">${esc(subhead)}</p>
  </div>
  <div class="site"><span class="mark"></span>diri.sh</div>
</div>
<div class="mac"><img src="${mac}" alt=""></div>
<div class="phone"><img src="${phone}" alt=""></div>`;

const dir = await mkdtemp(join(tmpdir(), 'diri-social-'));
try {
  const page = join(dir, 'card.html');
  const png = join(dir, 'card.png');
  const out = resolve(root, 'assets/social-card.jpg');
  await writeFile(page, html);
  await run(chrome, ['--headless=new', '--disable-gpu', '--hide-scrollbars', '--force-device-scale-factor=1', '--window-size=1200,630', `--screenshot=${png}`, `file://${page}`]).catch(async error => {
    if (!await stat(png).then(() => true, () => false)) throw error;
  });
  await run('sips', ['-s', 'format', 'jpeg', '-s', 'formatOptions', '84', png, '--out', out]);
  console.log(`assets/social-card.jpg: ${((await stat(out)).size / 1024).toFixed(1)} KB`);
} finally {
  await rm(dir, { recursive: true, force: true });
}
