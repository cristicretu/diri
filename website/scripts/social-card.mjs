// Draws the 1200×630 home page share card (assets/social-card.jpg): the top of the real home
// page in dark mode, without its navigation and buttons, photographed by headless Chrome.
// Usage: npm run og:home
import { execFile } from 'node:child_process';
import { createServer } from 'node:http';
import { mkdtemp, readFile, rm, stat } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { extname, join, resolve, sep } from 'node:path';
import { promisify } from 'node:util';
import { root } from './render.mjs';
import { inlineIcons } from './inline-icons.mjs';

const run = promisify(execFile);
const chrome = process.env.CHROME || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
const types = { '.html': 'text/html; charset=utf-8', '.css': 'text/css', '.js': 'text/javascript', '.svg': 'image/svg+xml' };

const card = `<style>
  html { overflow: hidden; }
  .site-header, .intro-actions { display: none !important; }
  .intro { padding-top: 44px !important; padding-bottom: 62px !important; }
</style>`;

const server = createServer(async (request, response) => {
  const path = new URL(request.url, 'http://card').pathname, file = resolve(root, `.${path === '/' ? '/index.html' : path}`);
  try {
    if (!file.startsWith(root + sep)) throw new Error('outside the site');
    const type = types[extname(file)];
    let body = await readFile(file, type && extname(file) !== '.svg' ? 'utf8' : undefined);
    if (typeof body === 'string') body = (await inlineIcons(body)).replaceAll('(prefers-color-scheme: light)', 'not all');
    if (path === '/') body = body.replace('</head>', `${card}</head>`);
    response.writeHead(200, { 'Content-Type': type || 'application/octet-stream' }).end(body);
  } catch { response.writeHead(404).end(); }
});
await new Promise(done => server.listen(0, '127.0.0.1', done));

const dir = await mkdtemp(join(tmpdir(), 'diri-social-'));
try {
  const png = join(dir, 'card.png');
  const out = resolve(root, 'assets/social-card.jpg');
  await run(chrome, ['--headless=new', '--use-angle=metal', '--force-color-profile=srgb', '--hide-scrollbars', '--force-device-scale-factor=1', '--window-size=1200,630', '--virtual-time-budget=3000', `--user-data-dir=${join(dir, 'profile')}`, `--screenshot=${png}`, `http://127.0.0.1:${server.address().port}/`], { timeout: 30000 }).catch(async error => {
    if (!await stat(png).then(() => true, () => false)) throw error;
  });
  await run('sips', ['-s', 'format', 'jpeg', '-s', 'formatOptions', '84', png, '--out', out]);
  console.log(`assets/social-card.jpg: ${((await stat(out)).size / 1024).toFixed(1)} KB`);
} finally {
  server.close(); server.closeAllConnections();
  await rm(dir, { recursive: true, force: true, maxRetries: 5 });
}
