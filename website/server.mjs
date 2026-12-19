import http from 'node:http';
import { readFile, stat } from 'node:fs/promises';
import { dirname, extname, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { SPECULATION, inlineIcons } from './scripts/inline-icons.mjs';
const root = resolve(dirname(fileURLToPath(import.meta.url)), process.argv.includes('--production') ? 'dist' : '.');
const port = Number(process.env.PORT || 4177);
const types = { '.html': 'text/html; charset=utf-8', '.css': 'text/css; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.svg': 'image/svg+xml', '.png': 'image/png', '.woff2': 'font/woff2', '.jpg': 'image/jpeg', '.xml': 'application/xml; charset=utf-8', '.txt': 'text/plain; charset=utf-8', '.md': 'text/markdown; charset=utf-8', '.json': 'application/json; charset=utf-8', '.webp': 'image/webp', '.mp4': 'video/mp4' };
http.createServer(async (req, res) => {
  try {
    const pathname = decodeURIComponent(new URL(req.url, 'http://localhost').pathname);
    if (pathname === '/speculation.json') { res.writeHead(200, { 'Content-Type': 'application/speculationrules+json' }).end(JSON.stringify(SPECULATION)); return; }
    let file = resolve(root, '.' + pathname);
    if (file !== root && !file.startsWith(root + sep)) { res.writeHead(403).end(); return; }
    if ((await stat(file)).isDirectory()) {
      if (!pathname.endsWith('/')) { res.writeHead(301, { Location: pathname + '/' }).end(); return; }
      file = resolve(file, 'index.html');
    }
    const type = extname(file);
    const content = ['.html', '.css'].includes(type) ? inlineIcons(await readFile(file, 'utf8')) : await readFile(file);
    // Safari plays a video only from a server that sends parts of it.
    const part = /^bytes=(\d+)-(\d*)$/.exec(req.headers.range ?? '');
    if (part) { const end = part[2] ? +part[2] : content.length - 1; res.writeHead(206, { 'Content-Type': types[type] || 'application/octet-stream', 'Accept-Ranges': 'bytes', 'Content-Range': `bytes ${part[1]}-${end}/${content.length}` }).end(content.subarray(+part[1], end + 1)); return; }
    res.writeHead(200, { 'Accept-Ranges': 'bytes', 'Content-Type': types[type] || 'application/octet-stream', 'Cache-Control': type === '.html' ? 'max-age=5' : 'no-cache', 'Speculation-Rules': '"/speculation.json"' });
    res.end(content);
  } catch {
    const fallback = await readFile(resolve(root, '404.html')).catch(() => 'Not found');
    res.writeHead(404, { 'Content-Type': 'text/html; charset=utf-8' }).end(fallback);
  }
}).listen(port, '127.0.0.1', () => console.log(`Diri website draft: http://localhost:${port}`));
