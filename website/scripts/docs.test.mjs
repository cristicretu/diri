// The docs MCP server (functions/mcp.js) and agent middleware (functions/_middleware.js)
// against the generated docs, with no network.
import assert from 'node:assert/strict';
import test from 'node:test';
import { readFile } from 'node:fs/promises';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { onRequest } from '../functions/mcp.js';
import { onRequest as middleware, wantsMarkdown, markdownTwinFor } from '../functions/_middleware.js';
import { rank } from '../docs-search.js';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const env = { ASSETS: { fetch: async url => {
  try { return new Response(await readFile(resolve(root, '.' + new URL(url).pathname))); }
  catch { return new Response('Not found', { status: 404 }); }
} } };
const rpc = async (body, init = {}) => onRequest({ env, request: new Request('https://diri.sh/mcp', { method: 'POST', body: JSON.stringify(body), headers: { 'Content-Type': 'application/json' }, ...init }) });
const call = async (name, args) => (await (await rpc({ jsonrpc: '2.0', id: 1, method: 'tools/call', params: { name, arguments: args } })).json()).result;

test('initialize negotiates a supported protocol version and advertises tools and resources', async () => {
  const reply = await (await rpc({ jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: '2025-03-26' } })).json();
  assert.equal(reply.result.protocolVersion, '2025-03-26');
  assert.equal(reply.result.serverInfo.name, 'diri-docs');
  assert.deepEqual(reply.result.capabilities, { tools: {}, resources: {} });
  const unknown = await (await rpc({ jsonrpc: '2.0', id: 2, method: 'initialize', params: { protocolVersion: '1999-01-01' } })).json();
  assert.equal(unknown.result.protocolVersion, '2025-06-18');
});

test('notifications get 202 and no body', async () => {
  const response = await rpc({ jsonrpc: '2.0', method: 'notifications/initialized' });
  assert.equal(response.status, 202);
});

test('tools/list exposes the three read-only tools', async () => {
  const reply = await (await rpc({ jsonrpc: '2.0', id: 1, method: 'tools/list' })).json();
  assert.deepEqual(reply.result.tools.map(tool => tool.name), ['search_docs', 'read_doc', 'list_docs']);
});

test('search finds the MCP tool reference and read_doc returns Markdown', async () => {
  const hits = JSON.parse((await call('search_docs', { query: 'diri_open_sessions' })).content[0].text);
  assert.ok(hits.some(hit => hit.read === 'mcp-tools'), 'diri_open_sessions is documented');
  const page = await call('read_doc', { page: 'https://diri.sh/docs/mcp/#docs-mcp' });
  assert.equal(page.isError, false);
  assert.match(page.content[0].text, /^# MCP server/);
});

test('read_doc reads 1.0 docs, agents, releases, and overview', async () => {
  for (const page of ['1.0/cli', 'https://diri.sh/docs/1.0/', 'agents/claude-code', 'agents', 'overview', 'whats-new']) {
    const res = await call('read_doc', { page });
    assert.equal(res.isError, false, `read_doc failed for ${page}`);
    assert.match(res.content[0].text, /^# /);
  }
});

test('read_doc rejects paths outside allowed Markdown twins', async () => {
  for (const page of ['../functions/mcp', '..%2Fsecret', 'agents/../functions/mcp', 'nope']) {
    assert.equal((await call('read_doc', { page })).isError, true, `should reject ${page}`);
  }
});

test('list_docs lists every page once', async () => {
  const pages = JSON.parse((await call('list_docs', {})).content[0].text);
  assert.ok(pages.length >= 10);
  assert.equal(new Set(pages.map(page => page.page)).size, pages.length);
});

test('resources/list and resources/read serve Markdown resources', async () => {
  const list = await (await rpc({ jsonrpc: '2.0', id: 1, method: 'resources/list' })).json();
  assert.deepEqual(
    list.result.resources.map(r => r.uri),
    ['diri://overview', 'diri://llms.txt', 'diri://agents', 'diri://benchmarks', 'diri://releases'],
  );
  for (const uri of ['diri://overview', 'diri://llms.txt', 'diri://agents', 'diri://benchmarks', 'diri://releases']) {
    const read = await (await rpc({ jsonrpc: '2.0', id: 2, method: 'resources/read', params: { uri } })).json();
    assert.equal(read.result.contents.length, 1, `resource ${uri}`);
    assert.equal(read.result.contents[0].uri, uri);
    assert.equal(read.result.contents[0].mimeType, 'text/markdown');
    assert.match(read.result.contents[0].text, /^# /);
  }
  const missing = await (await rpc({ jsonrpc: '2.0', id: 3, method: 'resources/read', params: { uri: 'diri://unknown' } })).json();
  assert.equal(missing.error.code, -32602);
});

test('unknown methods and malformed bodies are JSON-RPC errors', async () => {
  assert.equal((await (await rpc({ jsonrpc: '2.0', id: 1, method: 'prompts/list' })).json()).error.code, -32601);
  const bad = await onRequest({ env, request: new Request('https://diri.sh/mcp', { method: 'POST', body: '{' }) });
  assert.equal((await bad.json()).error.code, -32700);
});

test('ranking prefers title matches and requires every word', () => {
  const index = [{ t: 'Worktrees and review', u: '/a/', x: 'branches' }, { t: 'Sessions', u: '/b/', x: 'worktrees mentioned here' }];
  assert.deepEqual(rank(index, 'worktrees').map(e => e.u), ['/a/', '/b/']);
  assert.deepEqual(rank(index, 'worktrees branches').map(e => e.u), ['/a/']);
});

test('wantsMarkdown negotiates Accept headers accurately', () => {
  assert.equal(wantsMarkdown('text/markdown'), true);
  assert.equal(wantsMarkdown('text/markdown, text/html;q=0.9'), true);
  assert.equal(wantsMarkdown('text/plain'), true);
  assert.equal(wantsMarkdown('text/plain, text/html;q=0.5'), true);
  assert.equal(wantsMarkdown('text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8'), false);
  assert.equal(wantsMarkdown('*/*'), false);
  assert.equal(wantsMarkdown('text/html, text/markdown;q=0.5'), false);
  assert.equal(wantsMarkdown('text/markdown;q=0'), false);
  assert.equal(wantsMarkdown(''), false);
  assert.equal(wantsMarkdown(null), false);
});

test('markdownTwinFor maps HTML routes to Markdown twins', () => {
  assert.equal(markdownTwinFor('/'), '/index.md');
  assert.equal(markdownTwinFor('/docs/'), '/docs/index.md');
  assert.equal(markdownTwinFor('/docs/1.0/'), '/docs/1.0/index.md');
  assert.equal(markdownTwinFor('/docs/mcp/'), '/docs/mcp.md');
  assert.equal(markdownTwinFor('/docs/mcp'), '/docs/mcp.md');
  assert.equal(markdownTwinFor('/agents/'), '/agents/index.md');
  assert.equal(markdownTwinFor('/agents/claude-code/'), '/agents/claude-code.md');
  assert.equal(markdownTwinFor('/whats-new/'), '/whats-new/index.md');
  assert.equal(markdownTwinFor('/whats-new/2.0.18/'), '/whats-new/2.0.18.md');
  assert.equal(markdownTwinFor('/guides/'), null);
  assert.equal(markdownTwinFor('/assets/app.js'), null);
  assert.equal(markdownTwinFor('/mcp'), null);
});

test('middleware serves Markdown with X-Markdown-Tokens for Accept: text/markdown', async () => {
  let nextCalled = false;
  const response = await middleware({
    env,
    request: new Request('https://diri.sh/docs/mcp/', { headers: { Accept: 'text/markdown, text/html;q=0.9' } }),
    next: async () => { nextCalled = true; return new Response('<html></html>', { headers: { 'Content-Type': 'text/html' } }); },
  });
  assert.equal(nextCalled, false);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get('Content-Type'), 'text/markdown; charset=utf-8');
  assert.equal(response.headers.get('Vary'), 'Accept');
  const body = await response.text();
  assert.match(body, /^# MCP server/);
  assert.equal(response.headers.get('X-Markdown-Tokens'), String(Math.ceil(body.length / 4)));
  const link = response.headers.get('Link') || '';
  assert.ok(link.includes('<https://diri.sh/llms.txt>; rel="describedby"; type="text/markdown"'));
  assert.ok(link.includes('<https://diri.sh/mcp>; rel="service-desc"; type="application/json"'));
});

test('middleware serves HTML with Link discovery headers for browsers', async () => {
  const response = await middleware({
    env,
    request: new Request('https://diri.sh/docs/mcp/', { headers: { Accept: 'text/html,application/xhtml+xml,*/*;q=0.8' } }),
    next: async () => new Response('<html><body>ok</body></html>', { status: 200, headers: { 'Content-Type': 'text/html; charset=utf-8' } }),
  });
  assert.equal(response.status, 200);
  assert.equal(response.headers.get('Content-Type'), 'text/html; charset=utf-8');
  assert.ok((response.headers.get('Vary') || '').includes('Accept'));
  const link = response.headers.get('Link') || '';
  assert.ok(link.includes('<https://diri.sh/llms.txt>; rel="describedby"; type="text/markdown"'));
  assert.ok(link.includes('<https://diri.sh/mcp>; rel="service-desc"; type="application/json"'));
  assert.ok(link.includes('<https://diri.sh/docs/mcp.md>; rel="alternate"; type="text/markdown"'));
});

test('middleware passes static assets and non-HTML paths through untouched', async () => {
  for (const path of ['/assets/style.css', '/mcp', '/.well-known/mcp/server-card.json', '/docs/mcp.md']) {
    const sentinel = new Response('raw', { status: 200, headers: { 'Content-Type': 'text/plain' } });
    const response = await middleware({
      env,
      request: new Request(`https://diri.sh${path}`, { headers: { Accept: 'text/markdown' } }),
      next: async () => sentinel,
    });
    assert.equal(response, sentinel, `should pass through ${path}`);
  }
});
