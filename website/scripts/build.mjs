import { cp, mkdir, readFile, readdir, rm, writeFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { dirname, resolve, extname, basename } from 'node:path';
import { fileURLToPath } from 'node:url';
import { sitePages } from './site.mjs';
import { ASSET_CACHE, PAGE_CACHE, SPECULATION, inlineIcons } from './inline-icons.mjs';

const MATH_FNS = new Set(['calc', 'min', 'max', 'clamp']);
function minifyCss(css) {
  let out = '';
  let i = 0;
  const n = css.length;
  const mathStack = [];
  let mathDepth = 0;
  let pendingSpace = false;
  const lastWord = () => {
    let j = out.length - 1;
    while (j >= 0 && /[a-zA-Z-]/.test(out[j])) j--;
    return out.slice(j + 1).toLowerCase();
  };
  const emit = text => {
    if (pendingSpace) {
      const prev = out[out.length - 1] || '';
      const next = text[0] || '';
      const dropBefore = next === '{' || next === '}' || next === ';' || next === ',' || next === '>' || next === '~' || next === ')' || (next === '+' && !mathDepth);
      const dropAfter = prev === '{' || prev === '}' || prev === ';' || prev === ',' || prev === '>' || prev === '~' || prev === '(' || prev === ':' || (prev === '+' && !mathDepth);
      if (out.length && !dropBefore && !dropAfter) out += ' ';
      pendingSpace = false;
    }
    out += text;
  };
  while (i < n) {
    const ch = css[i];
    if (ch === '/' && css[i + 1] === '*') {
      i += 2;
      while (i < n && !(css[i] === '*' && css[i + 1] === '/')) i++;
      i += 2;
      pendingSpace = true;
      continue;
    }
    if (ch === '"' || ch === "'") {
      let j = i + 1;
      while (j < n && css[j] !== ch) { if (css[j] === '\\') j++; j++; }
      emit(css.slice(i, j + 1));
      i = j + 1;
      continue;
    }
    if ((ch === 'u' || ch === 'U') && /^url\(/i.test(css.slice(i, i + 4))) {
      let j = i + 4;
      while (j < n && /\s/.test(css[j])) j++;
      if (css[j] === '"' || css[j] === "'") {
        const q = css[j++];
        while (j < n && css[j] !== q) { if (css[j] === '\\') j++; j++; }
        j++;
        while (j < n && css[j] !== ')') j++;
      } else {
        while (j < n && css[j] !== ')') { if (css[j] === '\\') j++; j++; }
      }
      const inner = css.slice(i + 4, j).trim();
      emit(`url(${inner})`);
      i = j + 1;
      continue;
    }
    if (/\s/.test(ch)) {
      while (i < n && /\s/.test(css[i])) i++;
      pendingSpace = true;
      continue;
    }
    if (ch === '(') {
      const isMath = MATH_FNS.has(lastWord());
      mathStack.push(isMath);
      if (isMath) mathDepth++;
      emit('(');
      i++;
      continue;
    }
    if (ch === ')') {
      if (mathStack.pop()) mathDepth--;
      emit(')');
      i++;
      continue;
    }
    if (ch === '}' && out.endsWith(';')) out = out.slice(0, -1);
    emit(ch);
    i++;
  }
  return out;
}

const REGEX_AFTER_KW = new Set(['return', 'case', 'throw', 'in', 'of', 'typeof', 'void', 'delete', 'new', 'yield', 'await', 'else', 'do', 'export', 'default']);
const CTRL_PAREN_KW = new Set(['if', 'while', 'for', 'with']);
const NO_ASI_AFTER = new Set(['{', ';', ',', '(', '[', '?', ':', '=', '=>', '&&', '||', '??', '+', '-', '*', '/', '%', '**', '===', '!==', '==', '!=', '<', '>', '<=', '>=', '&', '|', '^', '<<', '>>', '>>>', '+=', '-=', '*=', '/=', '%=', '**=', '&&=', '||=', '??=', '&=', '|=', '^=', '<<=', '>>=', '>>>=', '...', '.', '?.', '!', '~', 'else', 'do', 'in', 'of', 'typeof', 'void', 'delete', 'new', 'await', 'const', 'let', 'var', 'function', 'class', 'export', 'import', 'from', 'as', 'case']);
const NO_ASI_BEFORE = new Set(['}', ')', ']', '.', '?.', ',', ';', ':', '?', '&&', '||', '??', 'else', 'catch', 'finally']);
const RESTRICTED_NL = new Set(['return', 'throw', 'break', 'continue', 'yield', '++', '--']);
const MULTI_OPS = ['>>>=', '===', '!==', '>>>', '<<=', '>>=', '**=', '&&=', '||=', '??=', '...', '?.', '=>', '++', '--', '**', '<<', '>>', '<=', '>=', '==', '!=', '&&', '||', '??', '+=', '-=', '*=', '/=', '%=', '&=', '|=', '^='];
const ID_START = /[$_\p{ID_Start}]/u;
const ID_CONT = /[$_\u200C\u200D\p{ID_Continue}]/u;

function minifyJs(code) {
  let out = '';
  let i = 0;
  const n = code.length;
  const tplStack = [];
  const parenStack = [];
  let prev = null; // { type, val }
  let pendingNl = false;
  let pendingSp = false;

  const canStartRegex = () => {
    if (!prev) return true;
    if (prev.type === 'word') return REGEX_AFTER_KW.has(prev.val);
    if (prev.type === 'num' || prev.type === 'str' || prev.type === 'tplEnd' || prev.type === 'regex') return false;
    if (prev.val === ']' || prev.val === '++' || prev.val === '--') return false;
    if (prev.val === ')') return prev.ctrlParen === true;
    return true;
  };

  const emitTok = (type, val, extra = null) => {
    if (prev) {
      let sep = '';
      if (pendingNl) {
        const keepNl = RESTRICTED_NL.has(prev.val)
          || (!NO_ASI_AFTER.has(prev.val) && !NO_ASI_BEFORE.has(val));
        if (keepNl) sep = '\n';
      }
      if (!sep) {
        const prevWord = prev.type === 'word' || prev.type === 'num';
        const nextWord = type === 'word' || type === 'num';
        if (prevWord && nextWord) sep = ' ';
        else if (prev.val === '+' && (val === '+' || val === '++')) sep = ' ';
        else if (prev.val === '-' && (val === '-' || val === '--')) sep = ' ';
        else if (prev.val === '/' && (val === '/' || val === '*')) sep = ' ';
        else if (prev.val === 'in' && type === 'regex') sep = ' ';
        else if (prev.type === 'num' && val === '.' && !prev.val.includes('.')) sep = ' ';
        else if (pendingSp && prev.type === 'word' && type === 'regex') sep = ' ';
      }
      out += sep;
    }
    out += val;
    prev = extra ? { type, val, ...extra } : { type, val };
    pendingNl = false;
    pendingSp = false;
  };

  const scanTemplate = () => {
    let start = i;
    while (i < n) {
      const c = code[i];
      if (c === '\\') { i += 2; continue; }
      if (c === '`') {
        i++;
        out += code.slice(start, i);
        prev = { type: 'tplEnd', val: '`' };
        pendingNl = false;
        pendingSp = false;
        return;
      }
      if (c === '$' && code[i + 1] === '{') {
        i += 2;
        out += code.slice(start, i);
        tplStack.push(0);
        prev = { type: 'punct', val: '${' };
        pendingNl = false;
        pendingSp = false;
        return;
      }
      i++;
    }
    out += code.slice(start);
  };

  while (i < n) {
    const ch = code[i];
    if (ch === '\r' || ch === '\n' || ch === '\u2028' || ch === '\u2029') {
      pendingNl = true;
      i++;
      continue;
    }
    if (ch === ' ' || ch === '\t' || ch === '\f' || ch === '\v' || ch === '\u00A0') {
      pendingSp = true;
      i++;
      continue;
    }
    if (ch === '/' && code[i + 1] === '/') {
      i += 2;
      while (i < n && code[i] !== '\n' && code[i] !== '\r' && code[i] !== '\u2028' && code[i] !== '\u2029') i++;
      continue;
    }
    if (ch === '/' && code[i + 1] === '*') {
      i += 2;
      let hasNl = false;
      while (i < n && !(code[i] === '*' && code[i + 1] === '/')) {
        if (code[i] === '\n' || code[i] === '\r') hasNl = true;
        i++;
      }
      i += 2;
      if (hasNl) pendingNl = true; else pendingSp = true;
      continue;
    }
    if (ch === '"' || ch === "'") {
      let j = i + 1;
      while (j < n && code[j] !== ch) { if (code[j] === '\\') j++; j++; }
      emitTok('str', code.slice(i, j + 1));
      i = j + 1;
      continue;
    }
    if (ch === '`') {
      if (prev) {
        const sep = pendingNl && (RESTRICTED_NL.has(prev.val) || !NO_ASI_AFTER.has(prev.val)) ? '\n' : '';
        out += sep;
      }
      out += '`';
      i++;
      scanTemplate();
      continue;
    }
    if (ch === '/' && canStartRegex()) {
      let j = i + 1;
      let inClass = false;
      while (j < n) {
        const c = code[j];
        if (c === '\\') { j += 2; continue; }
        if (c === '[') inClass = true;
        else if (c === ']') inClass = false;
        else if (c === '/' && !inClass) break;
        j++;
      }
      j++;
      while (j < n && /[a-zA-Z]/.test(code[j])) j++;
      emitTok('regex', code.slice(i, j));
      i = j;
      continue;
    }
    if ((ch >= '0' && ch <= '9') || (ch === '.' && code[i + 1] >= '0' && code[i + 1] <= '9')) {
      let j = i;
      if (code[j] === '0' && /[xXbBoO]/.test(code[j + 1] || '')) {
        j += 2;
        while (j < n && /[0-9a-fA-F_]/.test(code[j])) j++;
      } else {
        while (j < n && /[0-9_]/.test(code[j])) j++;
        if (code[j] === '.') { j++; while (j < n && /[0-9_]/.test(code[j])) j++; }
        if (code[j] === 'e' || code[j] === 'E') {
          j++;
          if (code[j] === '+' || code[j] === '-') j++;
          while (j < n && /[0-9_]/.test(code[j])) j++;
        }
      }
      if (code[j] === 'n') j++;
      emitTok('num', code.slice(i, j));
      i = j;
      continue;
    }
    if (ch === '#' && i + 1 < n && ID_START.test(code[i + 1])) {
      let j = i + 2;
      while (j < n && ID_CONT.test(code[j])) j++;
      emitTok('word', code.slice(i, j));
      i = j;
      continue;
    }
    if (ID_START.test(ch)) {
      let j = i + 1;
      while (j < n && ID_CONT.test(code[j])) j++;
      emitTok('word', code.slice(i, j));
      i = j;
      continue;
    }
    if (ch === '{') {
      if (tplStack.length) tplStack[tplStack.length - 1]++;
      emitTok('punct', '{');
      i++;
      continue;
    }
    if (ch === '}') {
      if (tplStack.length) {
        if (tplStack[tplStack.length - 1] === 0) {
          tplStack.pop();
          out += '}';
          i++;
          scanTemplate();
          continue;
        }
        tplStack[tplStack.length - 1]--;
      }
      emitTok('punct', '}');
      i++;
      continue;
    }
    if (ch === '(') {
      parenStack.push(prev?.type === 'word' && CTRL_PAREN_KW.has(prev.val));
      emitTok('punct', '(');
      i++;
      continue;
    }
    if (ch === ')') {
      const ctrlParen = parenStack.pop() || false;
      emitTok('punct', ')', { ctrlParen });
      i++;
      continue;
    }
    let op = ch;
    for (const m of MULTI_OPS) {
      if (code.startsWith(m, i)) { op = m; break; }
    }
    emitTok('punct', op);
    i += op.length;
  }
  return out;
}

const BLOCK_TAGS = 'html|head|meta|link|title|script|style|body|main|section|header|footer|nav|article|aside|div|ul|ol|li|table|thead|tbody|tr|th|td|dl|dt|dd|figure|figcaption|h[1-6]|p|button|form|hr|br|svg|g|path';
const BLOCK_AFTER = new RegExp(`(<\\/?(?:${BLOCK_TAGS})\\b[^>]*>)[ \\t]*\\n[ \\t]*(?=<)`, 'gi');
const BLOCK_BEFORE = new RegExp(`(?<=>)[ \\t]*\\n[ \\t]*(?=<\\/?(?:${BLOCK_TAGS})\\b)`, 'gi');
function minifyHtml(html) {
  const parts = [];
  const preserve = /(<script\b[^>]*>[\s\S]*?<\/script>|<style\b[^>]*>[\s\S]*?<\/style>|<pre\b[^>]*>[\s\S]*?<\/pre>|<code\b[^>]*>[\s\S]*?<\/code>|<textarea\b[^>]*>[\s\S]*?<\/textarea>|<div\b[^>]*\bclass="[^"]*\bfit\b[^"]*"[^>]*>[\s\S]*?<\/div>)/gi;
  let last = 0;
  for (const m of html.matchAll(preserve)) {
    if (m.index > last) parts.push(tightenHtmlChunk(html.slice(last, m.index)));
    let block = m[0];
    if (/^<script\b[^>]*type="application\/ld\+json"/i.test(block)) {
      block = block.replace(/(<script\b[^>]*>)([\s\S]*?)(<\/script>)/i, (_, a, body, b) => a + JSON.stringify(JSON.parse(body)) + b);
    }
    parts.push(block);
    last = m.index + m[0].length;
  }
  if (last < html.length) parts.push(tightenHtmlChunk(html.slice(last)));
  return parts.join('').trim();
}
function tightenHtmlChunk(chunk) {
  return chunk
    .replace(/<!--[\s\S]*?-->/g, '')
    .replace(/^[ \t]+|[ \t]+$/gm, '')
    .replace(/\n{2,}/g, '\n')
    .replace(BLOCK_BEFORE, '')
    .replace(BLOCK_AFTER, '$1');
}

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const output = resolve(root, 'dist');
await rm(output, { recursive: true, force: true });
await mkdir(output, { recursive: true });
const pages = new Map(await Promise.all(['index.html', '404.html', 'guides/index.html', 'guides/first-agent/index.html', 'guides/never-lose-work/index.html', 'guides/parallel-agents/index.html', 'guides/agent-teams/index.html', 'guides/review-changes/index.html', 'guides/scheduled-tasks/index.html', 'guides/remote-sessions/index.html', 'guides/shortcuts/index.html', 'guides/iphone/index.html', 'whats-new/index.html', ...await sitePages()].map(async file => [file, await inlineIcons(await readFile(resolve(root, file), 'utf8'))])));
const hashed = [];
const hashedNames = new Map();
for (const file of ['style.css', 'guides.css', 'downloads.js', 'guides.js', 'stats.js', 'home.js', 'docs.css', 'docs.js']) {
  const raw = inlineIcons(await readFile(resolve(root, file), 'utf8'));
  const ext = extname(file);
  const content = ext === '.css' ? minifyCss(raw) : minifyJs(raw);
  const hash = createHash('sha256').update(content).digest('hex').slice(0, 12);
  const name = `${basename(file, ext)}.${hash}${ext}`;
  hashed.push(name);
  hashedNames.set(file, name);
  await writeFile(resolve(output, name), content);
  for (const [page, html] of pages) pages.set(page, html.replaceAll(file, name));
}
// Inline tiny render-blocking assets after asset hashing so filename replacement never touches inline code.
const safeInline = s => s.replace(/<\/script/gi, '<\\/script');
const navJs = safeInline(minifyJs(await readFile(resolve(root, 'nav.js'), 'utf8')));
const homeCss = minifyCss(inlineIcons(await readFile(resolve(root, 'home.css'), 'utf8')));
for (const [page, html] of pages) {
  pages.set(page, html.replace('<script src="/nav.js"></script>', () => `<script>${navJs}</script>`));
}
// Preload critical home module and LCP poster right after charset (deduplicating any source hints), and run home.js ahead of deferred downloads/stats.
const homeJsName = hashedNames.get('home.js');
const homeScriptTag = `<script type="module" src="${homeJsName}"></script>`;
const downloadsScriptTag = `<script type="module" src="${hashedNames.get('downloads.js')}"></script>`;
const indexHtml = pages.get('index.html')
  .replace(new RegExp(`\\s*<link\\s+rel="modulepreload"\\s+href="${homeJsName.replace(/\./g, '\\.')}"[^>]*>`, 'gi'), '')
  .replace(/\s*<link\s+rel="preload"\s+as="image"\s+href="\/assets\/clips\/pages-dark-wide\.webp"[^>]*>/gi, '');
const lcpPoster = indexHtml.match(/<video\b[^>]*\bposter="([^"]+)"/)?.[1];
const posterPreload = lcpPoster ? `<link rel="preload" as="image" href="${lcpPoster}" fetchpriority="high" media="(prefers-reduced-motion: no-preference)">` : '';
pages.set('index.html', indexHtml
  .replace('<meta charset="utf-8">', `<meta charset="utf-8"><link rel="modulepreload" href="${homeJsName}" fetchpriority="high">${posterPreload}`)
  .replace('<link rel="stylesheet" href="home.css">', () => `<style>${homeCss}</style>`)
  .replace(homeScriptTag, '')
  .replace(downloadsScriptTag, `<script type="module" src="${homeJsName}" fetchpriority="high"></script>${downloadsScriptTag}`));
for (const file of ['robots.txt', 'sitemap.xml', '_redirects', 'favicon.svg', 'favicon-96.png', 'apple-touch-icon.png', 'assets', 'index.md', 'llms.txt', 'llms-full.txt', '.well-known']) {
  await cp(resolve(root, file), resolve(output, file), { recursive: true });
}
await writeFile(resolve(output, 'docs-search.js'), minifyJs(await readFile(resolve(root, 'docs-search.js'), 'utf8')));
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
  const minified = minifyHtml(content);
  pages.set(file, minified);
  await mkdir(dirname(resolve(output, file)), { recursive: true });
  await writeFile(resolve(output, file), minified);
}
// Agents read the raw Markdown and the search index beside each page.
for (const dir of ['docs', 'agents', 'whats-new']) {
  for (const file of await readdir(resolve(root, dir), { recursive: true }).catch(() => [])) {
    if (/\.(md|json)$/.test(file)) await cp(resolve(root, dir, file), resolve(output, dir, file));
  }
}
const scriptHashes = [...new Set([...pages.values()].flatMap(html =>
  [...html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/g)]
    .filter(m => !/\bsrc=/.test(m[1]))
    .map(match => `'sha256-${createHash('sha256').update(match[2]).digest('base64')}'`)
))].join(' ');
await writeFile(resolve(output, 'speculation.json'), JSON.stringify(SPECULATION));
const headers = `/*
  Speculation-Rules: "/speculation.json"
  X-Content-Type-Options: nosniff
  Referrer-Policy: strict-origin-when-cross-origin
  Content-Security-Policy: default-src 'self'; script-src 'self' ${scriptHashes}; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self'; connect-src 'self' https://api.github.com; object-src 'none'; base-uri 'self'; frame-ancestors 'none'; form-action 'none'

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
