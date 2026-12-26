import { cp, mkdir, readFile, readdir, rm, writeFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { dirname, resolve, extname, basename } from 'node:path';
import { fileURLToPath } from 'node:url';
import { sitePages } from './site.mjs';
import { ASSET_CACHE, PAGE_CACHE, SPECULATION, inlineIcons } from './inline-icons.mjs';
const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const output = resolve(root, 'dist');
await rm(output, { recursive: true, force: true });
await mkdir(output, { recursive: true });
const pages = new Map(await Promise.all(['index.html', '404.html', 'guides/index.html', 'guides/first-agent/index.html', 'guides/never-lose-work/index.html', 'guides/parallel-agents/index.html', 'guides/agent-teams/index.html', 'guides/review-changes/index.html', 'guides/scheduled-tasks/index.html', 'guides/remote-sessions/index.html', 'guides/shortcuts/index.html', 'guides/iphone/index.html', 'whats-new/index.html', ...await sitePages()].map(async file => [file, await inlineIcons(await readFile(resolve(root, file), 'utf8'))])));
const hashed = [];
for (const file of ['nav.js', 'style.css', 'home.css', 'guides.css', 'downloads.js', 'guides.js', 'stats.js', 'home.js', 'docs.css', 'docs.js']) {
  const content = inlineIcons(await readFile(resolve(root, file), 'utf8'));
  const hash = createHash('sha256').update(content).digest('hex').slice(0, 12);
  const ext = extname(file);
  const name = `${basename(file, ext)}.${hash}${ext}`;
  hashed.push(name);
  await writeFile(resolve(output, name), content);
  for (const [page, html] of pages) pages.set(page, html.replaceAll(file, name));
}
for (const file of ['robots.txt', 'sitemap.xml', '_redirects', 'favicon.svg', 'favicon-96.png', 'apple-touch-icon.png', 'assets', 'index.md', 'llms.txt', 'llms-full.txt', 'docs-search.js', '.well-known']) {
  await cp(resolve(root, file), resolve(output, file), { recursive: true });
}
// Share cards and video get content hashes so social unfurlers fetch new versions immediately.
for (const file of ['assets/social-card.jpg', 'assets/share.mp4']) {
  const content = await readFile(resolve(root, file));
  const hash = createHash('sha256').update(content).digest('hex').slice(0, 12);
  const ext = extname(file);
  const name = `${dirname(file)}/${basename(file, ext)}.${hash}${ext}`;
  hashed.push(name);
  await writeFile(resolve(output, name), content);
  for (const [page, html] of pages) pages.set(page, html.replaceAll(`https://diri.sh/${file}`, `https://diri.sh/${name}`));
}
// Share cards: the hashed images only, not the bookkeeping beside them.
await mkdir(resolve(output, 'og'), { recursive: true });
for (const file of await readdir(resolve(root, 'og'))) {
  if (!file.endsWith('.jpg')) continue;
  const content = await readFile(resolve(root, 'og', file));
  const hash = createHash('sha256').update(content).digest('hex').slice(0, 12);
  const name = `${basename(file, '.jpg')}.${hash}.jpg`;
  await writeFile(resolve(output, 'og', name), content);
  for (const [page, html] of pages) pages.set(page, html.replaceAll(`https://diri.sh/og/${file}`, `https://diri.sh/og/${name}`));
}
for (const [file, content] of pages) {
  await mkdir(dirname(resolve(output, file)), { recursive: true });
  await writeFile(resolve(output, file), content);
}
// Agents read the raw Markdown and the search index beside each page.
for (const dir of ['docs', 'agents', 'whats-new']) {
  for (const file of await readdir(resolve(root, dir), { recursive: true }).catch(() => [])) {
    if (/\.(md|json)$/.test(file)) await cp(resolve(root, dir, file), resolve(output, dir, file));
  }
}
const jsonHashes = [...new Set([...pages.values()].flatMap(html =>
  [...html.matchAll(/<script type="application\/ld\+json">([\s\S]*?)<\/script>/g)]
    .map(match => `'sha256-${createHash('sha256').update(match[1]).digest('base64')}'`)
))].join(' ');
await writeFile(resolve(output, 'speculation.json'), JSON.stringify(SPECULATION));
const headers = `/*
  Speculation-Rules: "/speculation.json"
  X-Content-Type-Options: nosniff
  Referrer-Policy: strict-origin-when-cross-origin
  Content-Security-Policy: default-src 'self'; script-src 'self' ${jsonHashes}; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self'; connect-src 'self' https://api.github.com; object-src 'none'; base-uri 'self'; frame-ancestors 'none'; form-action 'none'

https://:project.pages.dev/*
  X-Robots-Tag: noindex

https://:version.:project.pages.dev/*
  X-Robots-Tag: noindex

/speculation.json
  Content-Type: application/speculationrules+json
  Cache-Control: ${ASSET_CACHE}

${['/', '/docs/*', '/guides/*', '/agents/*', '/whats-new/*'].map(path => `${path}\n  Cache-Control: ${PAGE_CACHE}`).join('\n\n')}

/.well-known/mcp/server-card.json
  Content-Type: application/json
  Access-Control-Allow-Origin: *
  Cache-Control: ${PAGE_CACHE}

/*.md
  Content-Type: text/markdown; charset=utf-8
  Cache-Control: ${PAGE_CACHE}

/llms.txt
  Content-Type: text/markdown; charset=utf-8
  Cache-Control: ${PAGE_CACHE}

/llms-full.txt
  Content-Type: text/markdown; charset=utf-8
  Cache-Control: ${PAGE_CACHE}

/assets/*
  Cache-Control: ${ASSET_CACHE}

/og/*
  Cache-Control: public, max-age=31536000, immutable

${hashed.map(file => `/${file}\n  Cache-Control: public, max-age=31536000, immutable`).join('\n\n')}
`;
await writeFile(resolve(output, '_headers'), headers);
console.log('Built website/dist for Cloudflare Pages (static assets only).');
