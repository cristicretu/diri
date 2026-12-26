// Builds diri.sh/docs from docs-src/*.md: one static page per doc, raw Markdown
// beside it for agents, a search index, and llms.txt. Run through scripts/site.mjs.
import { readFile, readdir } from 'node:fs/promises';
import { resolve } from 'node:path';
import { WORDS, plainArg } from './mcp-words.mjs';
import { root, site, repo, today, esc, slugify, plain, inline, render, frontmatter, header, footer, ogPath } from './render.mjs';


// Two sets: Diri 2.0, and the archived Diri 1.0 docs.
// Every page in a set's folder must appear in its nav exactly once.
const V2 = { source: 'docs-src', base: '/docs/', name: 'Diri docs', nav: [
  { group: 'Getting started', pages: [
    ['index', 'file'], ['install', 'download'], ['quickstart', 'new-agent'], ['keyboard-shortcuts', 'keyboard'],
  ] },
  { group: 'Working with agents', pages: [
    ['chats', 'chat'], ['terminals', 'terminal'], ['sessions', 'sidebar'], ['worktrees', 'branch'], ['notes', 'note'], ['scheduled-tasks', 'clock'], ['plugins', 'puzzle'],
  ] },
  { group: 'Beyond the window', pages: [
    ['iphone', 'phone'], ['remote-hosts', 'server'], ['computer-use', 'monitor'],
  ] },
  { group: 'Reference', pages: [
    ['agents', 'apps'], ['benchmarks', 'clock'], ['mcp', 'plug'], ['mcp-tools', 'code'], ['writing-plugins', 'edit'], ['accounts', 'user'], ['security', 'shield'], ['troubleshooting', 'lifebuoy'],
  ] },
] };
const V1 = { source: 'docs-src/1.0', base: '/docs/1.0/', name: 'Diri 1.0 docs', old: true, nav: [
  { group: 'Getting started', pages: [
    ['index', 'file'], ['install', 'download'], ['quickstart', 'new-agent'], ['keyboard-shortcuts', 'keyboard'],
  ] },
  { group: 'Working with agents', pages: [
    ['sessions', 'terminal'], ['worktrees', 'branch'], ['notes', 'note'], ['scheduled-tasks', 'clock'], ['accounts', 'user'],
  ] },
  { group: 'Automation', pages: [
    ['mcp', 'plug'], ['mcp-tools', 'code'], ['cli', 'terminal'], ['agents', 'apps'],
  ] },
  { group: 'Remote', pages: [
    ['remote-hosts', 'server'],
  ] },
  { group: 'Reference', pages: [
    ['security', 'shield'], ['troubleshooting', 'lifebuoy'],
  ] },
] };

// ── The MCP tool reference is generated from the Rust catalog ───────────────
const TOOL_GROUPS_1 = [
  ['Start and manage agents', ['spawn_agent', 'spawn_agents', 'fork_agent', 'manage_agent', 'release_agent', 'list_agents', 'get_status']],
  ['Talk to agents and wait', ['send_prompt', 'wait_any', 'wait_for_agent', 'read_output']],
  ['Tracked tasks', ['submit_task', 'submit_tasks', 'get_task', 'wait_for_task', 'report_task', 'answer_task', 'cancel_task', 'list_tasks']],
  ['Split panes', ['get_layout', 'manage_layout']],
  ['Lineage', ['whoami', 'list_children', 'wait_for_children', 'summarize_children', 'report_to_parent']],
  ['Code and worktrees', ['get_diff', 'integrate', 'create_worktree', 'list_worktrees', 'remove_worktree', 'get_artifacts', 'quick_open_include']],
  ['Schedules', ['schedule_agent', 'list_schedules', 'delete_schedule']],
  ['Browser', ['browser', 'test_run']],
  ['Notes', ['list_notes', 'read_note', 'write_note', 'edit_note', 'replace_section', 'create_note', 'delete_note', 'start_from_note', 'note_history']],
];

const TOOL_GROUPS_2 = [
  ['Sessions', ['diri_open_session', 'diri_open_sessions', 'diri_list_sessions', 'diri_read_session', 'diri_send_message', 'diri_wait_for_session', 'diri_close_session', 'diri_tag_agent', 'diri_list_hosts']],
  ['Parents and children', ['diri_whoami', 'diri_list_children', 'diri_report_to_parent', 'diri_submit_result', 'diri_set_parent']],
  ['The window', ['diri_split_pane', 'diri_open_browser']],
  ['Notes', ['diri_notes_list', 'diri_notes_read', 'diri_notes_create', 'diri_notes_append', 'diri_notes_update_block', 'diri_notes_delete_block', 'diri_notes_replace']],
  ['Schedules', ['diri_schedule_agent', 'diri_list_schedules', 'diri_delete_schedule']],
  ['Events from other apps', ['diri_list_event_sources', 'diri_connect_source', 'diri_create_route', 'diri_update_route', 'diri_list_routes', 'diri_delete_route', 'diri_list_route_runs', 'diri_events_log', 'diri_events_replay', 'diri_events_reply']],
];

function schemaType(schema = {}) {
  if (schema.enum?.includes('shell') && !schema.enum.includes('chat') && schema.enum.length > 6) return `agent label or \`shell\` ([list](/docs/agents/))`;
  if (schema.enum) return schema.enum.map(v => `\`${v}\``).join(', ');
  if (schema.type === 'array') return `${schemaType(schema.items)} array`.replace(/^object array$/, 'array of objects');
  return schema.type || 'any';
}

function toolMarkdown(catalog, set) {
  const toolGroups = set.old ? TOOL_GROUPS_1 : TOOL_GROUPS_2;
  const said = tool => { if (set.old) return tool.description; if (!WORDS[tool.name]) throw new Error(`scripts/mcp-words.mjs has no words for ${tool.name}`); return WORDS[tool.name]; };
  const arg1 = text => set.old ? text : plainArg(text);
  const byName = new Map(catalog.tools.map(tool => [tool.name, tool]));
  const placed = new Set();
  const groups = toolGroups.map(([name, list]) => [name, list.filter(n => byName.has(n))]);
  for (const [, list] of groups) list.forEach(n => placed.add(n));
  const rest = catalog.tools.map(t => t.name).filter(n => !placed.has(n));
  if (rest.length) groups.push(['Other', rest]);
  let md = '';
  for (const [group, names] of groups) {
    if (!names.length) continue;
    md += `\n## ${group}\n\n`;
    for (const name of names) {
      const tool = byName.get(name);
      md += `### \`${name}\`\n\n${said(tool).replace(/\|/g, '/')}\n\n`;
      const props = Object.entries(tool.inputSchema?.properties || {});
      const required = new Set(tool.inputSchema?.required || []);
      if (!props.length) { md += 'No arguments.\n\n'; continue; }
      md += '| Argument | Type | Notes |\n| --- | --- | --- |\n';
      props.sort(([a], [b]) => Number(required.has(b)) - Number(required.has(a)));
      for (const [arg, schema] of props) {
        const notes = [required.has(arg) ? '**Required.**' : '', arg1(schema.description || ''), schema.default !== undefined ? `Default \`${JSON.stringify(schema.default)}\`.` : '',
          schema.items?.properties ? `Each item: ${Object.keys(schema.items.properties).map(k => `\`${k}\``).join(', ')}.` : ''].filter(Boolean).join(' ');
        md += `| \`${arg}\` | ${schemaType(schema)} | ${notes.replace(/\|/g, '/')} |\n`;
      }
      md += '\n';
    }
  }
  return md;
}

function sidebar(set, current, pages) {
  const groups = set.nav.map(({ group, pages: list }) => `<div class="docs-group"><div class="docs-group-head">${esc(group)}</div><ul>${list.map(([slug, icon]) => {
    const page = pages.get(slug);
    if (!page) return '';
    return `<li><a class="docs-row" href="${urlIn(set, slug)}"${slug === current ? ' aria-current="page"' : ''}><span class="icon" data-icon="${icon}" aria-hidden="true"></span><span>${esc(page.meta.nav || page.meta.title)}</span></a></li>`;
  }).join('')}</ul></div>`).join('');
  return `<nav class="docs-sidebar" id="docs-sidebar" aria-label="Documentation">
          <button class="docs-search" type="button" data-open-search><span class="icon" data-icon="search" aria-hidden="true"></span><span>Search docs</span><kbd>⌘K</kbd></button>
          ${groups}
          <div class="docs-sidebar-foot"><a href="/llms.txt"><span class="icon" data-icon="markdown" aria-hidden="true"></span>llms.txt</a><a href="/docs/mcp/#docs-mcp"><span class="icon" data-icon="plug" aria-hidden="true"></span>Docs MCP</a><a href="${set.old ? '/docs/' : '/docs/1.0/'}"><span class="icon" data-icon="clock" aria-hidden="true"></span>${set.old ? 'Diri 2.0 docs' : 'Diri 1.0 docs'}</a></div>
        </nav>`;
}

const urlIn = (set, slug) => slug === 'index' ? set.base : `${set.base}${slug}/`;
const mdIn = (set, slug) => `${set.base}${slug}.md`;

function template({ set, slug, meta, html, toc, group, prev, next, pages }) {
  const pageUrl = to => urlIn(set, to);
  const url = site + pageUrl(slug);
  const title = slug === 'index' ? (set.old ? 'Diri 1.0 documentation' : 'Documentation · Diri') : `${meta.title} · ${set.name}`;
  const crumbs = [
    { name: 'Home', item: `${site}/` },
    { name: 'Docs', item: `${site}/docs/` },
    ...(set.old ? [{ name: 'Diri 1.0', item: `${site}/docs/1.0/` }] : []),
    ...(slug === 'index' ? [] : [{ name: meta.title, item: url }]),
  ];
  const ld = JSON.stringify({
    '@context': 'https://schema.org',
    '@graph': [
      { '@type': 'TechArticle', headline: meta.title, description: meta.description, url, inLanguage: 'en', dateModified: today, publisher: { '@type': 'Organization', name: 'Diri', url: site + '/' }, isPartOf: { '@type': 'WebSite', name: 'Diri', url: site + '/' } },
      { '@type': 'BreadcrumbList', itemListElement: crumbs.map((c, i) => ({ '@type': 'ListItem', position: i + 1, name: c.name, item: c.item })) },
    ],
  });
  const raw = mdIn(set, slug);
  const ask = `https://claude.ai/new?q=${encodeURIComponent(`Read ${site}${raw} and help me with diri.`)}`;
  const newer = V2.nav.some(({ pages: list }) => list.some(([to]) => to === slug)) ? urlIn(V2, slug) : '/docs/';
  const tocHtml = toc.length > 1 ? `<span>On this page</span>${toc.map(t => `<a href="#${t.id}">${esc(t.text)}</a>`).join('')}` : '';
  const pager = `<nav class="docs-pager" aria-label="Previous and next">${prev ? `<a class="prev" href="${pageUrl(prev)}"><span>Previous</span>${esc(pages.get(prev).meta.title)}</a>` : '<span></span>'}${next ? `<a class="next" href="${pageUrl(next)}"><span>Next</span>${esc(pages.get(next).meta.title)}</a>` : '<span></span>'}</nav>`;
  return `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta name="color-scheme" content="dark light">
  <meta name="theme-color" content="#0f0f10" media="(prefers-color-scheme: dark)">
  <meta name="theme-color" content="#ffffff" media="(prefers-color-scheme: light)">
  <title>${esc(title)}</title>
  <meta name="description" content="${esc(meta.description)}">
  <meta name="robots" content="${set.old ? 'noindex, follow' : 'index, follow, max-image-preview:large'}">
  <link rel="canonical" href="${url}">
  <link rel="alternate" type="text/markdown" href="${raw}">
  <link rel="describedby" type="text/markdown" href="/llms.txt">
  <meta property="og:type" content="article">
  <meta property="og:site_name" content="Diri">
  <meta property="og:title" content="${esc(meta.title)}">
  <meta property="og:description" content="${esc(meta.description)}">
  <meta property="og:url" content="${url}">
  <meta property="og:image" content="${site}${ogPath(set.old ? '/docs/1.0/' : pageUrl(slug))}">
  <meta property="og:image:width" content="1200">
  <meta property="og:image:height" content="630">
  <meta property="og:image:alt" content="${esc(meta.title)}: diri documentation">
  <meta name="twitter:card" content="summary_large_image">
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <script src="/nav.js"></script>
  <link rel="stylesheet" href="/style.css">
  <link rel="stylesheet" href="/guides.css">
  <link rel="stylesheet" href="/docs.css">
  <script src="/docs.js" defer blocking="render"></script>
  <script type="application/ld+json">${ld}</script>
  <script type="module" src="/stats.js"></script>
</head>
<body class="guide-page docs-page">
  <a class="skip-link" href="#main">Skip to content</a>
  <div class="site-wrap">
    ${header('Docs')}
    <div class="docs-shell">
      <button class="docs-menu" type="button" aria-expanded="false" aria-controls="docs-sidebar"><span class="icon" data-icon="sidebar" aria-hidden="true"></span>${esc(group)}<span class="docs-menu-sep">/</span><strong>${esc(meta.nav || meta.title)}</strong></button>
      ${sidebar(set, slug, pages)}
      <main id="main" class="docs-main" data-raw="${raw}" data-search="${set.base}search.json">
        <header class="docs-heading"><span class="eyebrow">${esc(group)}</span><h1>${esc(meta.title)}</h1><p>${inline(meta.lead || meta.description)}</p></header>
        <article class="docs-content">
${set.old ? `          <p class="docs-version">These are the docs for Diri 1.0. For the current version, see <a href="${newer}">the 2.0 docs</a>.</p>\n` : ''}${html}
        </article>
        ${pager}
      </main>
      <aside class="docs-rail" aria-label="On this page">
        <div class="docs-rail-inner">${tocHtml ? `<nav class="docs-toc">${tocHtml}</nav>` : ''}
          <div class="docs-actions"><button type="button" data-copy-page><span class="icon" data-icon="copy" aria-hidden="true"></span><span>Copy as Markdown</span></button><a href="${raw}"><span class="icon" data-icon="markdown" aria-hidden="true"></span>View Markdown</a><a href="${ask}" rel="noopener"><span class="icon" data-icon="external-link" aria-hidden="true"></span>Ask Claude</a><a href="${repo}/edit/main/website/${set.source}/${slug}.md" rel="noopener"><span class="icon" data-icon="github" aria-hidden="true"></span>Edit on GitHub</a></div>
        </div>
      </aside>
    </div>
    ${footer}
  </div>
  <div class="docs-search-dialog" hidden>
    <div class="docs-search-scrim" data-close-search></div>
    <div class="docs-search-panel" role="dialog" aria-modal="true" aria-label="Search documentation">
      <label class="docs-search-input"><span class="icon" data-icon="search" aria-hidden="true"></span><input type="search" placeholder="Search the docs" autocomplete="off" spellcheck="false" aria-controls="docs-search-results"><kbd>esc</kbd></label>
      <ul id="docs-search-results" class="docs-search-results" role="listbox"></ul>
      <div class="docs-search-foot"><span><kbd>↑</kbd><kbd>↓</kbd> to move</span><span><kbd>↵</kbd> to open</span></div>
    </div>
  </div>
</body>
</html>
`;
}

// ── Build ───────────────────────────────────────────────────────────────────
export async function buildDocs() {
  const [now, before] = [await buildSet(V2), await buildSet(V1)];
  return {
    outputs: new Map([...now.outputs, ...before.outputs]), full: now.full, llms: now.llms,
    legacyLlms: before.llms.filter(line => line.startsWith('- ')),
    cards: [...now.cards, before.cards[0]], urls: now.urls,
  };
}

async function buildSet(set) {
  const source = resolve(root, set.source), pageUrl = slug => urlIn(set, slug), dir = set.base.slice(1);
  const files = (await readdir(source)).filter(f => f.endsWith('.md'));
  const pages = new Map();
  for (const file of files) {
    const slug = file.replace(/\.md$/, '');
    const { meta, body } = frontmatter(await readFile(resolve(source, file), 'utf8'), file);
    let markdown = body;
    if (markdown.includes('{{mcp-tools}}')) {
      const catalog = JSON.parse(await readFile(resolve(source, 'mcp-tools.json'), 'utf8'));
      markdown = markdown.replace('{{mcp-tools}}', toolMarkdown(catalog, set).trim());
    }
    pages.set(slug, { meta, markdown });
  }
  // DOCS_DRAFT=1 previews while some pages are still being written.
  const order = set.nav.flatMap(({ group, pages: list }) => list.map(([slug]) => ({ slug, group }))).filter(({ slug }) => !process.env.DOCS_DRAFT || pages.has(slug));
  for (const { slug } of order) if (!pages.has(slug)) throw new Error(`${set.source}/${slug}.md is in its nav but missing`);
  for (const slug of pages.keys()) if (!order.some(o => o.slug === slug)) throw new Error(`${set.source}/${slug}.md is not in its nav`);

  const outputs = new Map();
  const search = [];
  const llms = [];
  let full = '';
  let lastGroup = '';
  for (const [n, { slug, group }] of order.entries()) {
    const { meta, markdown } = pages.get(slug);
    const { html, toc } = await render(markdown);
    const prev = order[n - 1]?.slug;
    const next = order[n + 1]?.slug;
    const path = slug === 'index' ? `${dir}index.html` : `${dir}${slug}/index.html`;
    outputs.set(path, template({ set, slug, meta, html, toc, group, prev, next, pages }));
    const rawMd = `# ${meta.title}\n\n> ${meta.description}\n\n${markdown}`;
    outputs.set(`${dir}${slug}.md`, rawMd);
    full += `\n\n---\n\nSource: ${site}${pageUrl(slug)}\n\n${rawMd}`;
    if (group !== lastGroup) { llms.push(`\n## ${group}\n`); lastGroup = group; }
    llms.push(`- [${meta.title}](${site}${mdIn(set, slug)}): ${meta.description}`);

    // Search: the page itself, then each section with its first words.
    search.push({ t: meta.title, g: group, u: pageUrl(slug), x: meta.description });
    const sections = markdown.split(/^(?=#{2,3} )/m);
    for (const section of sections) {
      const head = section.match(/^(#{2,3}) (.+)$/m);
      if (!head || section.indexOf(head[0]) !== 0) continue;
      const body = plain(section.slice(head[0].length).replace(/```[\s\S]*?```/g, ' ').replace(/^\|.*\n\|[\s:|-]+\|\s*$/gm, '').replace(/^\|.*$/gm, m => m.replace(/\|/g, ' ')).replace(/^> \[!\w+\]/gm, ''));
      const id = slugify(head[2]);
      search.push({ t: plain(head[2]), p: meta.title, g: group, u: `${pageUrl(slug)}#${id}`, x: body.slice(0, 220) });
    }
  }
  outputs.set(`${dir}search.json`, JSON.stringify(search) + '\n');
  const cards = order.map(({ slug, group }) => ({ url: pageUrl(slug), eyebrow: slug === 'index' ? 'Documentation' : `Docs · ${group}`, title: pages.get(slug).meta.title }));
  return { outputs, order, llms, full, cards, urls: order.map(({ slug }) => pageUrl(slug)) };
}

