import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFile, readdir, stat } from 'node:fs/promises';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { sitePages } from './site.mjs';
const root = resolve(dirname(fileURLToPath(import.meta.url)), '../dist');
const read = file => readFile(resolve(root, file), 'utf8');
const html = await read('index.html');
assert.match(html, /<html lang="en">/);
assert.equal((html.match(/<h1\b/g) || []).length, 1);
assert.match(html, /rel="canonical" href="https:\/\/diri\.sh\/"/);
assert.match(html, /<link rel="alternate" type="text\/markdown" href="\/index\.md">/);
assert.match(html, /name="description" content="[^"]{80,180}"/);
assert.match(html, /property="og:image" content="https:\/\/diri\.sh\/assets\/social-card\.[a-f0-9]{12}\.jpg"/);
assert.match(html, /name="twitter:image" content="https:\/\/diri\.sh\/assets\/social-card\.[a-f0-9]{12}\.jpg"/);
assert.match(html, /name="twitter:card" content="summary_large_image"/);
assert.doesNotMatch(html, /content="noindex/);
const data = JSON.parse(html.match(/<script type="application\/ld\+json">([\s\S]*?)<\/script>/)[1]);
assert.equal(data['@context'], 'https://schema.org');
assert.ok(data['@graph'].some(item => item['@type'] === 'WebSite' && item.url === 'https://diri.sh/'));
assert.ok(data['@graph'].some(item => item['@type'] === 'Organization'));
assert.ok(data['@graph'].some(item => item['@type'] === 'SoftwareApplication' && item.name === 'Diri'));
assert.ok(data['@graph'].some(item => item['@type'] === 'SoftwareSourceCode'));
assert.ok((html.match(/<h2 id="feature-/g) || []).length >= 6, 'Feature copy must be in the initial HTML');
// With motion off, home.js shows a clip's still picture in place of its poster.
for (const [, clip] of html.matchAll(/poster="\/([^"]+)\.webp"/g)) await stat(resolve(root, `${clip}-still.webp`));
const robots = await read('robots.txt');
assert.match(robots, /Allow: \//);
assert.match(robots, /Sitemap: https:\/\/diri\.sh\/sitemap\.xml/);
assert.match(await read('sitemap.xml'), /<loc>https:\/\/diri\.sh\/<\/loc>/);
assert.match(await read('404.html'), /content="noindex, follow"/);
assert.match(await read('_redirects'), /\/index\.html \/ 301/);
const headers = await read('_headers');
assert.match(headers, /connect-src 'self' https:\/\/api\.github\.com;/);
assert.match(html, /<script type="module" src="downloads\.[a-f0-9]{12}\.js"><\/script>/);
assert.match(html, /id="download-primary"[^>]+href="https:\/\/github\.com\/cristicretu\/diri\/releases"/);
assert.doesNotMatch(html, /releases\/latest/);
assert.match(headers, /https:\/\/:project\.pages\.dev\/\*\n  X-Robots-Tag: noindex/);
assert.match(headers, /https:\/\/:version\.:project\.pages\.dev\/\*\n  X-Robots-Tag: noindex/);
const pagePaths = ['index.html', '404.html', 'guides/index.html', 'guides/first-agent/index.html', 'guides/never-lose-work/index.html', 'guides/parallel-agents/index.html', 'guides/agent-teams/index.html', 'guides/review-changes/index.html', 'guides/scheduled-tasks/index.html', 'guides/remote-sessions/index.html', 'guides/shortcuts/index.html', 'guides/iphone/index.html', 'whats-new/index.html', ...await sitePages()];
const sitemap = await read('sitemap.xml');
const titles = new Set();
for (const page of new Set(pagePaths)) {
  const content = await read(page);
  assert.equal((content.match(/<h1\b/g) || []).length, 1, `${page}: one heading`);
  if (/^(guides|whats-new|docs|agents)\//.test(page)) {
    const url = 'https://diri.sh/' + page.replace(/index\.html$/, '');
    const archived = page.startsWith('docs/1.0/');
    assert.ok(content.includes(`rel="canonical" href="${url}"`), `${page}: canonical`);
    if (archived) {
      assert.match(content, /<meta name="robots" content="noindex, follow">/, `${page}: archived 1.0 page must be noindex, follow`);
      assert.ok(!sitemap.includes(`<loc>${url}</loc>`), `${page}: archived 1.0 page must not be in sitemap`);
    } else {
      assert.ok(sitemap.includes(`<loc>${url}</loc>`), `${page}: sitemap`);
      assert.doesNotMatch(content, /content="noindex/);
    }
    assert.match(content, /name="description" content="[^"]{80,180}"/);
    assert.match(content, /name="twitter:card" content="summary_large_image"/);
    const title = content.match(/<title>(.*?)<\/title>/)[1];
    assert.ok(!titles.has(title), `${page}: unique title`);
    titles.add(title);
  }
  const og = content.match(/property="og:image" content="https:\/\/diri\.sh\/([^"]+)"/);
  if (page !== '404.html') { assert.ok(og, `${page}: share image`); await stat(resolve(root, og[1])); }
  for (const match of content.matchAll(/<script type="application\/ld\+json">([\s\S]*?)<\/script>/g)) {
    assert.equal(JSON.parse(match[1])['@context'], 'https://schema.org');
    const hash = createHash('sha256').update(match[1]).digest('base64');
    assert.ok(headers.includes(`'sha256-${hash}'`), `${page}: structured data allowed by CSP`);
  }
  for (const match of content.matchAll(/(?:src|href|poster)="([^"]+)"/g)) {
    const target = match[1];
    if (/^[a-z]+:/.test(target)) continue;
    const [path, fragment] = target.split('#');
    let file = path ? resolve(path.startsWith('/') ? root : dirname(resolve(root, page)), path.replace(/^\//, '')) : resolve(root, page);
    if ((await stat(file)).isDirectory()) file = resolve(file, 'index.html');
    await stat(file);
    if (fragment && file.endsWith('.html')) {
      const linked = await readFile(file, 'utf8');
      assert.ok(linked.includes(`id="${fragment}"`), `${page}: missing anchor ${target}`);
    }
  }
}
const llms = await read('llms.txt');
for (const md of ['index.md', 'agents/index.md', 'whats-new/index.md']) {
  assert.match(await read(md), /^# .+\n\n> .+/, `${md}: Markdown twin`);
}
const serverCard = JSON.parse(await read('.well-known/mcp/server-card.json'));
assert.equal(serverCard.endpoint, 'https://diri.sh/mcp', 'server-card.json: endpoint');
assert.equal(serverCard.transport?.endpoint, 'https://diri.sh/mcp', 'server-card.json: transport endpoint');
for (const page of pagePaths.filter(page => page.startsWith('docs/'))) {
  const md = /^docs\/(1\.0\/)?index\.html$/.test(page) ? page.replace(/html$/, 'md') : page.replace(/\/index\.html$/, '.md');
  assert.match(await read(md), /^# .+\n\n> .+/, `${md}: Markdown twin`);
  assert.ok(llms.includes(`https://diri.sh/${md}`), `${md}: listed in llms.txt`);
}
const search = JSON.parse(await read('docs/search.json'));
assert.ok(search.length > 50 && search.every(entry => entry.t && entry.u), 'docs search index');
await stat(resolve(root, 'docs-search.js'));
for (const entry of await readdir(root)) assert.ok(!['README.md','CLOUDFLARE.md','package.json','server.mjs','scripts','.wrangler','node_modules'].includes(entry), `Source file leaked into build: ${entry}`);
const homeOg = html.match(/property="og:image" content="https:\/\/diri\.sh\/([^"]+)"/)?.[1];
assert.ok(homeOg && (await stat(resolve(root, homeOg))).size < 300_000);
assert.ok(html.includes(`name="twitter:image" content="https://diri.sh/${homeOg}"`), 'index.html: twitter:image matches og:image');
// The video apps play in place of the share card: the tags, the file itself, and nothing it is made from.
const video = html.match(/property="og:video" content="https:\/\/diri\.sh\/([^"]+)"/)?.[1];
assert.match(video || '', /^assets\/share\.[a-f0-9]{12}\.mp4$/);
assert.ok(html.includes(`property="og:video:secure_url" content="https://diri.sh/${video}"`), 'index.html: the same secure video');
assert.match(html, /property="og:video:type" content="video\/mp4"/);
const film = await readFile(resolve(root, video));
assert.equal(film.toString('latin1', 4, 8), 'ftyp', `${video}: an mp4`);
assert.ok(film.length < 3_000_000, `${video}: under 3 MB`);
assert.ok(film.indexOf('moov') < film.indexOf('mdat'), `${video}: starts before it has fully loaded`);
assert.ok((await readdir(resolve(root, 'og'))).every(file => /\.[a-f0-9]{12}\.jpg$/.test(file)), 'og: only hashed cards are published');
console.log('SEO/build checks passed: canonical metadata, schema, crawl files, preview exclusion, local assets, and public output.');
