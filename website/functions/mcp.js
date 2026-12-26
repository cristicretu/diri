// diri.sh/mcp: a read-only MCP server over these docs (streamable HTTP, stateless JSON responses).
// It only reads the static files the build already publishes: docs/search.json and Markdown twins.
import { rank } from '../docs-search.js';

const VERSIONS = ['2025-06-18', '2025-03-26', '2024-11-05'];
const SITE = 'https://diri.sh';
const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'POST, GET, OPTIONS',
  'Access-Control-Allow-Headers': 'Content-Type, Accept, Mcp-Protocol-Version, Mcp-Session-Id',
};

const TOOLS = [
  {
    name: 'search_docs',
    description: 'Search the Diri documentation (install, chats, terminals, changes, notes, schedules, computer use, iPhone, MCP tools, remote hosts, benchmarks, troubleshooting). Returns matching pages and sections with URLs. Read a hit with read_doc.',
    inputSchema: { type: 'object', properties: { query: { type: 'string', minLength: 1 }, limit: { type: 'number', minimum: 1, maximum: 20, default: 8 } }, required: ['query'] },
  },
  {
    name: 'read_doc',
    description: 'Read one Diri page as Markdown. page is a doc slug from list_docs (e.g. "mcp", "remote-hosts", "benchmarks"), "index" (docs index), "overview" (site overview), "agents" or "agents/<id>", "whats-new" or "whats-new/<ver>", or a diri.sh URL. Pages for the older Diri 1.0 start with "1.0/", e.g. "1.0/cli".',
    inputSchema: { type: 'object', properties: { page: { type: 'string', minLength: 1 } }, required: ['page'] },
  },
  {
    name: 'list_docs',
    description: 'List every Diri documentation page with its slug, section and one-line description.',
    inputSchema: { type: 'object', properties: {} },
  },
];

const RESOURCES = [
  { uri: 'diri://overview', name: 'Diri overview', description: 'Overview of Diri 2, supported platforms, install commands, capabilities, and measured performance.', mimeType: 'text/markdown', path: '/index.md' },
  { uri: 'diri://llms.txt', name: 'llms.txt', description: 'Curated Markdown index of Diri documentation, supported agents, and releases.', mimeType: 'text/markdown', path: '/llms.txt' },
  { uri: 'diri://agents', name: 'Supported agents', description: 'Every coding agent supported in Diri, with chat and terminal details.', mimeType: 'text/markdown', path: '/agents/index.md' },
  { uri: 'diri://benchmarks', name: 'Benchmarks', description: 'Measured startup time, resting memory, idle CPU, and frame rate for Diri 2.', mimeType: 'text/markdown', path: '/docs/benchmarks.md' },
  { uri: 'diri://releases', name: 'Releases', description: 'Release notes for Diri 2 and earlier versions.', mimeType: 'text/markdown', path: '/whats-new/index.md' },
];

const json = (body, status = 200, headers = {}) => new Response(body === null ? null : JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...CORS, ...headers } });
const ok = (id, result) => ({ jsonrpc: '2.0', id, result });
const fail = (id, code, message) => ({ jsonrpc: '2.0', id, error: { code, message } });
const text = (value, isError = false) => ({ content: [{ type: 'text', text: typeof value === 'string' ? value : JSON.stringify(value, null, 2) }], isError });

async function asset(env, request, path) {
  const response = await env.ASSETS.fetch(new URL(path, request.url));
  if (!response.ok) return null;
  return response.text();
}

const slugOf = url => url === '/docs/' ? 'index' : url.replace(/^\/docs\/|\/$/g, '');

function resolveDocPath(rawPage) {
  const raw = String(rawPage || '').trim();
  if (!raw || raw.includes('..') || raw.includes('\\') || /%2e|%2f/i.test(raw)) return null;
  const cleaned = raw
    .replace(/^https?:\/\/(?:www\.)?diri\.sh(?=\/|$)/i, '')
    .replace(/[#?].*$/, '')
    .replace(/\.md$/, '')
    .replace(/^\/+|\/+$/g, '');
  if (cleaned === 'overview' || /^https?:\/\/(?:www\.)?diri\.sh\/?(?:index\.md)?$/i.test(raw) || raw === '/index.md') {
    return '/index.md';
  }
  if (cleaned === 'agents' || cleaned === 'agents/index') return '/agents/index.md';
  if (/^agents\/[a-z0-9-]+$/.test(cleaned)) return `/${cleaned}.md`;
  if (cleaned === 'whats-new' || cleaned === 'whats-new/index') return '/whats-new/index.md';
  if (/^whats-new\/[0-9]+(?:\.[0-9]+)+(?:-[a-z0-9.-]+)?$/i.test(cleaned)) return `/${cleaned}.md`;
  const doc = cleaned.replace(/^docs(?:\/|$)/, '').replace(/^1\.0$/, '1.0/index') || 'index';
  if (/^(1\.0\/)?[a-z0-9-]+$/.test(doc)) return `/docs/${doc}.md`;
  return null;
}

async function call(name, args, env, request) {
  const index = JSON.parse(await asset(env, request, '/docs/search.json') || '[]');
  if (name === 'list_docs') {
    return text(index.filter(entry => !entry.p).map(entry => ({ page: slugOf(entry.u), title: entry.t, section: entry.g, description: entry.x, url: SITE + entry.u })));
  }
  if (name === 'search_docs') {
    const query = String(args.query || '').trim();
    if (!query) return text('query is required', true);
    const limit = Math.min(Math.max(Number(args.limit) || 8, 1), 20);
    const hits = rank(index, query, limit).map(entry => ({ title: entry.t, page: entry.p || entry.t, read: slugOf(entry.u.split('#')[0]), url: SITE + entry.u, excerpt: entry.x }));
    return text(hits.length ? hits : `No docs match "${query}". Try list_docs.`);
  }
  if (name === 'read_doc') {
    const path = resolveDocPath(args.page);
    if (!path) return text(`Unknown page "${args.page}". Use list_docs.`, true);
    const markdown = await asset(env, request, path);
    return markdown ? text(markdown) : text(`Unknown page "${args.page}". Use list_docs.`, true);
  }
  return null;
}

async function handle(message, env, request) {
  if (!message || typeof message !== 'object' || message.jsonrpc !== '2.0' || typeof message.method !== 'string') return fail(message?.id ?? null, -32600, 'Invalid Request');
  const { id, method, params = {} } = message;
  const notification = id === undefined;
  switch (method) {
    case 'initialize': {
      const version = VERSIONS.includes(params.protocolVersion) ? params.protocolVersion : VERSIONS[0];
      return ok(id, {
        protocolVersion: version,
        capabilities: { tools: {}, resources: {} },
        serverInfo: { name: 'diri-docs', version: '1.0.0' },
        instructions: 'Read-only access to the Diri documentation at https://diri.sh/docs/. Use search_docs to find a topic, read_doc for the full page, or resources/read for overview, llms.txt, agents, benchmarks, and releases. This server cannot control Diri; the diri MCP server inside the app does that.',
      });
    }
    case 'ping': return notification ? null : ok(id, {});
    case 'tools/list': return ok(id, { tools: TOOLS });
    case 'tools/call': {
      const result = await call(params.name, params.arguments || {}, env, request);
      return result ? ok(id, result) : fail(id, -32602, `Unknown tool: ${params.name}`);
    }
    case 'resources/list': return ok(id, {
      resources: RESOURCES.map(({ uri, name, description, mimeType }) => ({ uri, name, description, mimeType })),
    });
    case 'resources/read': {
      const uri = typeof params.uri === 'string' ? params.uri : '';
      const resource = RESOURCES.find(item => item.uri === uri);
      if (!resource) return fail(id, -32602, `Unknown resource: ${uri}`);
      const content = await asset(env, request, resource.path);
      if (content === null) return fail(id, -32603, `Resource unavailable: ${uri}`);
      return ok(id, { contents: [{ uri: resource.uri, mimeType: resource.mimeType, text: content }] });
    }
    default: return notification ? null : fail(id, -32601, `Method not found: ${method}`);
  }
}

export async function onRequest({ request, env }) {
  if (request.method === 'OPTIONS') return new Response(null, { status: 204, headers: CORS });
  if (request.method === 'GET') {
    // No server-initiated stream. Browsers get a pointer instead of a bare 405.
    if ((request.headers.get('Accept') || '').includes('text/event-stream')) return new Response(null, { status: 405, headers: { Allow: 'POST', ...CORS } });
    return json({
      name: 'diri-docs',
      transport: 'streamable-http',
      docs: `${SITE}/docs/mcp/#docs-mcp`,
      serverCard: `${SITE}/.well-known/mcp/server-card.json`,
      tools: TOOLS.map(tool => tool.name),
      resources: RESOURCES.map(resource => resource.uri),
    });
  }
  if (request.method !== 'POST') return new Response(null, { status: 405, headers: { Allow: 'POST, GET, OPTIONS', ...CORS } });
  let body;
  try { body = await request.json(); } catch { return json(fail(null, -32700, 'Parse error'), 400); }
  if (Array.isArray(body)) {
    const replies = (await Promise.all(body.map(message => handle(message, env, request)))).filter(Boolean);
    return replies.length ? json(replies) : json(null, 202);
  }
  const reply = await handle(body, env, request);
  return reply ? json(reply) : json(null, 202);
}
