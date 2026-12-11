// Pages outside the docs, generated from data the repository already has:
// one page per agent (docs-src/agents.json), comparisons (compare-src/*.md),
// and one page per release (whats-new-src/releases.json).
import { readFile, readdir } from 'node:fs/promises';
import { resolve } from 'node:path';
import { root, site, repo, today, esc, render, frontmatter, article, ogPath, footer } from './render.mjs';

const LOGOS = { 'claude-code': 'claude', codex: 'codex', copilot: 'copilot', cursor: 'cursor', gemini: 'gemini', kimi: 'kimi', opencode: 'opencode', pi: 'pi' };

const publisher = { '@type': 'Organization', name: 'Diri', url: `${site}/` };

// ── Agents ──────────────────────────────────────────────────────────────────
// docs-src/agents.json holds what Diri 2.0 does with each agent, checked against the app.
export async function loadAgents() {
  const { agents, chatOnly } = JSON.parse(await readFile(resolve(root, 'docs-src/agents.json'), 'utf8'));
  for (const a of agents) {
    if (!['main', 'other', 'none'].includes(a.chat) || !['full', 'partial', 'none'].includes(a.status)) throw new Error(`docs-src/agents.json: ${a.id} has an unknown chat or status`);
    a.logo = LOGOS[a.id];
    a.chatName ??= a.name;
  }
  agents.chatOnly = chatOnly;
  return agents;
}

const CHAT = { main: 'Yes', other: 'Yes, on this Mac', none: 'No' };
const STATUS = {
  full: 'Working, done, and when it needs you',
  partial: 'Working and done. Diri can’t tell when it is waiting for you',
  none: 'Not shown',
};

function agentMarkdown(agent, agents) {
  const n = agent.name;
  const chats = agent.chat !== 'none';
  const rows = [
    ['Chat in Diri', chats ? `Yes, as **${agent.chatName}** in the model picker` : 'No. Run it in a terminal'],
    [agent.status === 'none' ? 'Command' : 'Command Diri looks for', [`\`${agent.command}\``, agent.chatCommand && `\`${agent.chatCommand}\` for chats`].filter(Boolean).join(', ')],
    ['Status in a terminal', STATUS[agent.status]],
  ];
  if (agent.chat === 'main') rows.push(
    ['Models', 'The ones your installed version offers, with a reasoning setting where the model has one'],
    ['Permission modes', agent.id === 'claude-code' ? 'Full access, Auto, Ask first and Plan' : 'Full access, Ask first and Plan. Auto works the same as Full access'],
  );
  if (agent.chat === 'other') rows.push(
    ['Models', `The one set in ${n} itself`],
    ['Permission modes', 'Full access and Plan. Auto works the same as Full access, and Ask first works the same as Plan'],
  );
  rows.push(
    ['Can start other agents', agent.tools ? 'Yes, from chats and terminals' : chats ? 'Yes, from a chat' : 'No. Another agent can start a terminal for you and run it there'],
    ['Remote machines', agent.chat === 'main' ? 'Chats and terminals' : 'Terminals only'],
  );
  if (agent.id === 'pi') rows.find(r => r[0] === 'Can start other agents')[1] = 'No. Chats with other agents can start Pi for you';

  const intro = agent.status === 'none'
    ? `Diri 2.0 has no built-in support for ${n}. You can run it in a plain terminal, where it works as it does anywhere else, but the sidebar doesn’t show when it needs you. If you want its status in the sidebar, use [Diri 1.0](/docs/1.0/agents/).`
    : chats
      ? `You can use ${n} in Diri in two ways: as a chat, or in a terminal with its own interface. Both run the ${agent.chatCommand ? `${n} programs` : `\`${agent.command}\``} you installed and the account you signed in to.`
      : `${n} runs in a terminal in Diri, with its own interface. Diri starts the \`${agent.command}\` you installed and uses the account you signed in to.`;

  const install = agent.install
    ? `1. Install ${n}${agent.installRequirement ? ` (it needs ${agent.installRequirement})` : ''}:\n\n\`\`\`sh\n${agent.install}\n\`\`\`\n\n`
    : `1. Install ${n} with the [official guide](${agent.url}).\n`;
  const steps = [agent.signIn, '[Install Diri](/docs/install/) if you haven’t.'].filter(Boolean).map((s, i) => `${i + 2}. ${s}`).join('\n');

  const startChat = `### In a chat

Press <kbd>⌘</kbd><kbd>N</kbd>, pick a project, and choose **${agent.chatName}** in the model picker${agent.chat === 'other' ? ', under the **⋯** at the end of the list' : ''}. ${agent.chat === 'other' ? `It appears there once \`${agent.chatCommand || agent.command}\` is installed. ` : ''}Type what you want done and press <kbd>↩</kbd>. Choose **New worktree** first if it should work on its own copy of the project.`;
  const button = agent.startName || agent.name;
  const startTerminal = `### In a terminal

${agent.startNote || (agent.start
    ? `Press <kbd>⌘</kbd><kbd>N</kbd> and click **${button}** under the message box. If you don’t see it, look under **More**.`
    : `Open a terminal with <kbd>⌘</kbd><kbd>J</kbd> and type \`${agent.command}\`.${agent.status === 'none' ? '' : ` Diri recognises ${n} and shows its status in the sidebar.`}`)}`;

  const others = agents.filter(o => o.id !== agent.id).slice(0, 8).map(o => `[${o.name}](/agents/${o.id}/)`).join(' · ');
  const questions = [
    [`Does Diri need its own ${n} account?`, `No. ${n} uses its own sign-in, and you pay for it as you do today. Diri has no account of its own.`],
    ['What happens when I quit Diri?', `${n} keeps working. Open Diri again and the session is where you left it.${agent.id === 'claude-code' || agent.id === 'codex' ? ` Press <kbd>⌘</kbd><kbd>Y</kbd> for older ${n} conversations, including ones you had outside Diri.` : ''}`],
    ['Can I run several at once?', `Yes. Start as many sessions as you like. Give each its own worktree when they change the same project, so they don’t edit the same files. See [Changes and branches](/docs/worktrees/).`],
    [`Can ${n} run on another machine?`, agent.chat === 'main'
      ? `Yes. Connect a machine you can reach over SSH and pick it when you start the session. ${n} has to be installed and signed in there. See [Remote hosts](/docs/remote-hosts/).`
      : `In a terminal, yes, on any machine you can reach over SSH with ${n} installed.${chats ? ` Chats with ${n} run on your Mac only.` : ''} See [Remote hosts](/docs/remote-hosts/).`],
  ];

  return `${intro}
${agent.note ? `\n${agent.note}\n` : ''}
| | |
| --- | --- |
${rows.map(([k, v]) => `| ${k} | ${v} |`).join('\n')}

## Set up

${install}${steps}

${agent.status === 'none' ? '' : `Diri finds ${n} by itself. There is nothing to turn on.\n`}
## Start ${n}

${chats ? `${startChat}\n\n` : ''}${startTerminal}
${agent.tools || chats ? `
## Let it start others

${agent.chatName} chats can open more sessions, wait for them and read their answers. Ask in plain words:

> Split this into three parts. Make a worktree for each and start an agent in it. Wait for them, then tell me what changed.

The new sessions sit under the one that started them in the sidebar. [MCP server](/docs/mcp/) lists what else agents can do.
` : ''}
## Questions

${questions.map(([q, a]) => `### ${q}\n\n${a}`).join('\n\n')}

## Other agents

${others} · [All agents](/agents/)
`;
}

const agentLogo = (agent, size = 'lg') => agent.logo
  ? `<span class="agent-tile ${size}"><span class="icon" style="--icon:url('/assets/brand/${agent.logo}.svg')" aria-hidden="true"></span></span>`
  : `<span class="agent-tile ${size} letter" aria-hidden="true">${esc(agent.name[0])}</span>`;

async function buildAgents(outputs, cards, entries) {
  const agents = await loadAgents();
  for (const agent of agents) {
    const url = `/agents/${agent.id}/`;
    const n = agent.name;
    const md = agentMarkdown(agent, agents);
    const { html, toc } = await render(md);
    const title = `Run ${n} in parallel`;
    const how = agent.status === 'none' ? 'in a plain terminal' : agent.chat === 'none' ? 'in terminals' : 'as chats or in terminals';
    const description = agent.status === 'none'
      ? `Run ${n} in a plain terminal in Diri on your Mac. How to install it and start it, and what Diri can and can’t show about it.`
      : `Run several ${n} sessions side by side in Diri, ${how}. How to install it, start it, and see when one ${agent.status === 'partial' ? 'is done' : 'needs you'}.`;
    const lead = agent.status === 'none'
      ? `${n} runs in a plain terminal in Diri.`
      : `Use ${n} ${how}, as many at once as you need. The sidebar shows which are working${agent.status === 'partial' ? ' and which are done' : ' and which need you'}.`;
    const chips = ['Free and open source', agent.chat === 'none' ? 'Terminal' : 'Chat and terminal'];
    outputs.set(`agents/${agent.id}/index.html`, article({
      url, title, docTitle: `${n} on your Mac, several at once · Diri`, description, eyebrow: 'Agents', eyebrowHref: '/agents/',
      lead, chips,
      html, toc, raw: `/agents/${agent.id}.md`, cta: `Run ${n} in Diri`, heroIcon: agentLogo(agent),
      ld: { '@context': 'https://schema.org', '@type': 'TechArticle', headline: title, description, url: site + url, inLanguage: 'en', dateModified: today, publisher, about: { '@type': 'SoftwareApplication', name: n } },
    }));
    outputs.set(`agents/${agent.id}.md`, `# ${title}\n\n> ${description}\n\n${md}`);
    cards.push({ url, eyebrow: 'Agents', title, logo: agent.logo, letter: agent.logo ? undefined : n[0] });
    entries.push({ group: 'Agents', url, md: `/agents/${agent.id}.md`, title, description });
  }

  // Index: every agent with the facts that differ between them.
  const statusLabel = { full: 'Yes', partial: 'Working and done', none: 'No' };
  const md = `Some agents work as chats in Diri. All of them run in a terminal, with the interface you know. Diri uses the programs you installed and the accounts you signed in to.

| Agent | Chat | Status in a terminal | Command |
| --- | --- | --- | --- |
${agents.map(a => `| [${a.name}](/agents/${a.id}/) | ${CHAT[a.chat]} | ${statusLabel[a.status]} | \`${a.command}\` |`).join('\n')}

Chats marked “on this Mac” can’t run on a remote machine. Diri also chats with ${agents.chatOnly.slice(0, -1).map(a => a.name).join(', ')} and ${agents.chatOnly.at(-1).name} when they are installed.

If yours isn’t here, open a terminal in Diri and run it there. [Supported agents](/docs/agents/) has install commands and what each one supports.
`;
  const { html } = await render(md);
  const grid = `<ul class="agent-grid">${agents.map(a => `<li><a href="/agents/${a.id}/">${agentLogo(a, 'sm')}<span>${esc(a.name)}</span></a></li>`).join('')}</ul>`;
  const description = 'The coding agents you can run in Diri, from Claude Code and Codex to Gemini, Copilot and OpenCode, and which work as chats or in a terminal.';
  outputs.set('agents/index.html', article({
    url: '/agents/', title: 'Every agent, side by side', docTitle: 'Supported coding agents · Diri', description, eyebrow: 'Agents',
    lead: `Claude Code, Codex, Cursor, Gemini and ${agents.length - 4} more, with the programs and accounts you already have.`,
    html: grid + '\n' + html, cta: 'Run them all in Diri',
    ld: { '@context': 'https://schema.org', '@type': 'CollectionPage', headline: 'Supported coding agents', description, url: `${site}/agents/`, inLanguage: 'en', publisher },
  }));
  cards.push({ url: '/agents/', eyebrow: 'Agents', title: `${agents.length} coding agents, side by side` });
  return ['/agents/', ...agents.map(a => `/agents/${a.id}/`)];
}

// ── Comparisons ─────────────────────────────────────────────────────────────
async function buildCompare(outputs, cards, entries) {
  const dir = resolve(root, 'compare-src');
  const files = (await readdir(dir).catch(() => [])).filter(f => f.endsWith('.md')).sort();
  const list = [];
  for (const file of files) {
    const slug = file.replace(/\.md$/, '');
    const { meta, body } = frontmatter(await readFile(resolve(dir, file), 'utf8'), `compare-src/${file}`);
    const url = `/compare/${slug}/`;
    const { html, toc } = await render(body);
    outputs.set(`compare/${slug}/index.html`, article({
      url, title: meta.title, docTitle: `${meta.title}: ${meta.competitor} alternative · Diri`, description: meta.description, eyebrow: 'Compare', eyebrowHref: '/compare/',
      lead: meta.lead || meta.description, chips: [`Checked ${meta.checked}`, 'Sources linked'], html, toc, raw: `/compare/${slug}.md`, cta: 'Try Diri side by side',
      ld: { '@context': 'https://schema.org', '@type': 'TechArticle', headline: meta.title, description: meta.description, url: site + url, inLanguage: 'en', dateModified: meta.checked, publisher },
    }));
    outputs.set(`compare/${slug}.md`, `# ${meta.title}\n\n> ${meta.description}\n\n${body}`);
    cards.push({ url, eyebrow: 'Compare', title: meta.title });
    entries.push({ group: 'Compare', url, md: `/compare/${slug}.md`, title: meta.title, description: meta.description });
    list.push({ url, meta });
  }
  if (!list.length) return [];
  const md = `Honest notes on how Diri differs from other tools for running coding agents, and when the other tool is the better fit. Each page lists the sources it was checked against and the date.\n\n${list.map(({ url, meta }) => `### [${meta.title}](${url})\n\n${meta.description}`).join('\n\n')}\n`;
  const { html } = await render(md);
  const description = 'How Diri compares with other apps for running coding agents in parallel: what is different, where the alternative fits better, with sources.';
  outputs.set('compare/index.html', article({
    url: '/compare/', title: 'Diri compared', docTitle: 'Diri compared with other agent tools · Diri', description, eyebrow: 'Compare', html, cta: 'Try Diri',
    ld: { '@context': 'https://schema.org', '@type': 'CollectionPage', headline: 'Diri compared', description, url: `${site}/compare/`, inLanguage: 'en', publisher },
  }));
  cards.push({ url: '/compare/', eyebrow: 'Compare', title: 'Diri compared' });
  return ['/compare/', ...list.map(({ url }) => url)];
}

// ── Releases ────────────────────────────────────────────────────────────────
const clip = item => {
  if (!item.clip) return '';
  const missing = ['width', 'height', 'alt'].filter(key => !item[key]);
  if (missing.length) throw new Error(`whats-new-src/releases.json: clip ${item.clip} needs ${missing.join(', ')}`);
  return `<figure class="release-clip"><img src="${item.clip}" width="${item.width}" height="${item.height}" alt="${esc(item.alt)}" loading="lazy" decoding="async"></figure>`;
};
const releaseItems = release => release.items.map(item => `<article class="release-item">${clip(item)}<h3>${esc(item.title)}</h3><p>${esc(item.text)}</p></article>`).join('');

async function buildReleases(outputs, cards, entries) {
  const releases = JSON.parse(await readFile(resolve(root, 'whats-new-src/releases.json'), 'utf8'));
  const urls = [];
  for (const [i, release] of releases.entries()) {
    const url = `/whats-new/${release.version}/`;
    const title = `diri ${release.version}: ${release.headline}`;
    const newer = releases[i - 1];
    const older = releases[i + 1];
    const pager = `<nav class="docs-pager" aria-label="Other releases">${older ? `<a class="prev" href="/whats-new/${older.version}/"><span>Older</span>diri ${older.version}</a>` : '<span></span>'}${newer ? `<a class="next" href="/whats-new/${newer.version}/"><span>Newer</span>diri ${newer.version}</a>` : `<a class="next" href="/whats-new/"><span>All releases</span>What's new</a>`}</nav>`;
    const html = `<div class="whats-new release-page"><section class="release">${releaseItems(release)}</section></div>
<p>Every fix and smaller change is in the <a href="${repo}/releases/tag/v${release.version}">full release notes</a>. diri updates itself; this release shows up as a restart prompt when it is ready.</p>`;
    outputs.set(`whats-new/${release.version}/index.html`, article({
      url, title, docTitle: `${title} · Diri`, description: release.summary, eyebrow: `What's new · ${release.date}`, eyebrowHref: '/whats-new/',
      lead: release.summary, html, cta: `Get diri ${release.version}`, after: pager,
      ld: { '@context': 'https://schema.org', '@type': 'TechArticle', headline: title, description: release.summary, url: site + url, inLanguage: 'en', datePublished: new Date(`${release.date} 00:00 UTC`).toISOString().slice(0, 10), publisher },
    }));
    cards.push({ url, eyebrow: `Release · ${release.date}`, title: `diri ${release.version}`, subtitle: release.headline });
    entries.push({ group: 'Releases', url, title, description: release.summary });
    urls.push(url);
  }
  // The What's new index keeps its hand-written head; its releases come from the same data.
  const indexPath = resolve(root, 'whats-new/index.html');
  const index = await readFile(indexPath, 'utf8');
  const sections = releases.map(r => `<section class="release" id="v${r.version}"><header class="release-heading"><h2><a href="/whats-new/${r.version}/">diri ${r.version}</a></h2><span>${esc(r.date)}</span></header>${releaseItems(r)}</section>`).join('\n      ');
  outputs.set('whats-new/index.html', index
    .replace(/(<\/header>\n      )<section class="release"[\s\S]*<\/section>(\n    <\/main>)/, `$1${sections}$2`)
    .replace(/(<meta property="og:image" content=")[^"]+(")/, `$1${site}${ogPath('/whats-new/')}$2`));
  cards.push({ url: '/whats-new/', eyebrow: "What's new", title: `diri ${releases[0].version}`, subtitle: releases[0].headline });
  return ['/whats-new/', ...urls];
}

// Hand-written pages keep their HTML; only their share card is generated.
async function retagGuides(outputs, cards) {
  const pages = ['guides/index.html', ...(await readdir(resolve(root, 'guides'), { withFileTypes: true })).filter(d => d.isDirectory()).map(d => `guides/${d.name}/index.html`)];
  for (const page of pages.sort()) {
    const html = await readFile(resolve(root, page), 'utf8');
    const url = '/' + page.replace(/index\.html$/, '');
    const title = html.match(/<h1>(.*?)<\/h1>/)[1].replace(/<[^>]+>/g, '');
    outputs.set(page, html.replace(/(<meta property="og:image" content=")[^"]+(")/, `$1${site}${ogPath(url)}$2`));
    cards.push({ url, eyebrow: page === 'guides/index.html' ? 'Guides' : 'Guide', title });
  }
}

export async function buildPages() {
  const outputs = new Map();
  const cards = [];
  const entries = [];
  const urls = [
    ...await buildAgents(outputs, cards, entries),
    ...await buildCompare(outputs, cards, entries),
    ...await buildReleases(outputs, cards, entries),
  ];
  await retagGuides(outputs, cards);
  await syncFooters(outputs);
  return { outputs, cards, entries, urls };
}

// Hand-written pages share the generated footer, so a license or link change lands everywhere.
async function syncFooters(outputs) {
  outputs.set('index.html', await readFile(resolve(root, 'index.html'), 'utf8'));
  for (const [page, html] of outputs) {
    if (!page.endsWith('.html') || !html.includes('<footer class="site-footer">')) continue;
    outputs.set(page, html.replace(/<footer class="site-footer">[\s\S]*?<\/footer>/, () => footer));
  }
}
