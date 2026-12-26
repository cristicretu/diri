// Cloudflare Pages middleware for agent Markdown content negotiation and Link discovery headers.
const SITE = 'https://diri.sh';
const BASE_LINKS = `<${SITE}/llms.txt>; rel="describedby"; type="text/markdown", <${SITE}/mcp>; rel="service-desc"; type="application/json"`;
const SKIP_EXTENSIONS = /\.(?:js|css|json|md|xml|txt|svg|png|jpg|jpeg|webp|mp4|ico)$/i;

function isSkipped(pathname) {
  if (pathname === '/mcp' || pathname.startsWith('/mcp/')) return true;
  if (pathname.startsWith('/assets/') || pathname.startsWith('/og/') || pathname.startsWith('/.well-known/')) return true;
  return SKIP_EXTENSIONS.test(pathname);
}

export function markdownTwinFor(pathname) {
  if (!pathname || typeof pathname !== 'string' || isSkipped(pathname)) return null;
  if (pathname === '/') return '/index.md';
  const normalized = pathname.replace(/\/+$/, '');
  if (normalized === '/docs') return '/docs/index.md';
  if (normalized === '/docs/1.0') return '/docs/1.0/index.md';
  if (/^\/docs\/1\.0\/[a-z0-9-]+$/.test(normalized)) return `${normalized}.md`;
  if (/^\/docs\/[a-z0-9-]+$/.test(normalized)) return `${normalized}.md`;
  if (normalized === '/agents') return '/agents/index.md';
  if (/^\/agents\/[a-z0-9-]+$/.test(normalized)) return `${normalized}.md`;
  if (normalized === '/whats-new') return '/whats-new/index.md';
  if (/^\/whats-new\/[0-9]+(?:\.[0-9]+)+(?:-[a-z0-9.-]+)?$/i.test(normalized)) return `${normalized}.md`;
  return null;
}

export function wantsMarkdown(accept) {
  if (!accept || typeof accept !== 'string') return false;
  let md = -1;
  let plain = -1;
  let html = -1;
  for (const raw of accept.split(',')) {
    const parts = raw.trim().split(';');
    const type = parts[0].trim().toLowerCase();
    if (!type) continue;
    let q = 1;
    for (let i = 1; i < parts.length; i++) {
      const m = parts[i].trim().match(/^q\s*=\s*([0-9.]+)$/i);
      if (m) {
        const parsed = Number(m[1]);
        if (!Number.isNaN(parsed)) q = parsed;
      }
    }
    if (type === 'text/markdown' || type === 'text/x-markdown') md = Math.max(md, q);
    else if (type === 'text/plain') plain = Math.max(plain, q);
    else if (type === 'text/html' || type === 'application/xhtml+xml') html = Math.max(html, q);
  }
  const preferred = Math.max(md, plain);
  return preferred > 0 && preferred >= html;
}

export async function onRequest({ request, env, next }) {
  if (request.method !== 'GET') return next();
  const url = new URL(request.url);
  if (isSkipped(url.pathname)) return next();

  const mdPath = markdownTwinFor(url.pathname);
  if (mdPath && wantsMarkdown(request.headers.get('Accept'))) {
    const assetResponse = await env.ASSETS.fetch(new URL(mdPath, request.url));
    if (assetResponse.ok) {
      const body = await assetResponse.text();
      return new Response(body, {
        status: 200,
        headers: {
          'Content-Type': 'text/markdown; charset=utf-8',
          'Vary': 'Accept',
          'X-Markdown-Tokens': String(Math.ceil(body.length / 4)),
          'Link': BASE_LINKS,
        },
      });
    }
  }

  const response = await next();
  if (response.status === 200 && (response.headers.get('Content-Type') || '').toLowerCase().includes('text/html')) {
    const headers = new Headers(response.headers);
    const vary = headers.get('Vary');
    if (!vary || !vary.toLowerCase().split(',').map(v => v.trim()).includes('accept')) {
      headers.append('Vary', 'Accept');
    }
    const link = mdPath
      ? `${BASE_LINKS}, <${SITE}${mdPath}>; rel="alternate"; type="text/markdown"`
      : BASE_LINKS;
    headers.append('Link', link);
    return new Response(response.body, {
      status: response.status,
      statusText: response.statusText,
      headers,
    });
  }
  return response;
}
