// Generates every data-driven page on diri.sh: docs, agents, releases,
// index.md, llms.txt, the sitemap and the list of share cards. Output is committed,
// so the site previews with no build step. `--check` fails when anything is stale.
import { createHash } from 'node:crypto';
import { readFile, writeFile, mkdir, rm } from 'node:fs/promises';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { root, site, repo, today, ogKey } from './render.mjs';
import { buildDocs } from './docs.mjs';
import { buildPages } from './pages.mjs';

// Bump when scripts/og.mjs draws cards differently, so every card is redrawn.
export const CARD_DESIGN = 2;
export const cardHash = card => createHash('sha256').update(JSON.stringify([CARD_DESIGN, card])).digest('hex').slice(0, 16);

function rootMarkdown() {
  return `# Diri

> Native desktop app for macOS, Linux, and Windows—with an iPhone companion app over Tailscale—that runs 21 coding agents side by side in chats and real terminals on your own accounts. Free and open source (Apache-2.0), with no Diri account and no hosted relay.

## Platforms and availability

- **macOS:** macOS 14 or newer (Apple Silicon and Intel)
- **Linux:** glibc 2.35+ binaries and Nix flake
- **Windows:** Windows 10 and 11 (code-signed via SignPath Foundation)
- **iPhone:** TestFlight beta connecting directly to your machine over Tailscale
- **UI languages:** English (\`en\`), Spanish (\`es\`), Chinese (\`zh\`), Japanese (\`ja\`), and Korean (\`ko\`)
- **License and privacy:** Free and open source under \`Apache-2.0\`. No Diri account and no hosted relay—agents run locally with the CLIs and accounts you already use.

## Install

\`\`\`sh
# macOS (Homebrew)
brew install --cask diri

# Linux or macOS (Nix)
nix run github:cristicretu/diri
\`\`\`

Direct installers for macOS, Linux, and Windows are published on [GitHub Releases](${repo}/releases). See [Install Diri](${site}/docs/install.md) for details.

## Capabilities

- **Chats and real terminals side by side:** Use structured chat panes or full terminal interfaces in the same window.
- **21 coding agents:** Run Claude Code, Codex, Gemini CLI, OpenCode, Copilot CLI, Cursor, and 15 more ([all supported agents](${site}/agents/index.md)).
- **Second opinions in chat:** Mention \`@Codex\` (or another agent) inside a conversation to review or cross-check work.
- **Sessions survive restarts and crashes:** Quit or update Diri without stopping running agents; interrupted turns auto-resume after a crash.
- **Git worktrees and inline diff comments:** Give parallel sessions isolated branches, comment on lines in the diff, and track pull requests.
- **Agent teams over MCP:** Built-in MCP server lets agents open sessions, wait for children, share notes, and coordinate work.
- **Schedules and event triggers:** Run agents on a schedule or when events arrive from Slack, GitHub, Linear, Sentry, or Vercel.
- **SSH remote hosts:** Run chats and terminals on remote macOS, Linux, and Windows machines over SSH.
- **iPhone companion over Tailscale:** Follow active sessions, answer approvals, start work, and read notes away from the desk.
- **Plugins:** Extend Diri with custom tabs, skills, and MCP servers.

## Measured performance (Apple M4 Max)

- **Open to first frame:** 80 ms
- **Memory at rest:** 114.5 MB GUI (138.0 MB including daemon)
- **Per extra thread:** 0.73 MB
- **Frame rate:** 120 fps
- **Idle CPU:** 0.144%

Full methodology and measurements: [Benchmarks](${site}/docs/benchmarks.md).

## Links and machine-readable endpoints

- [Documentation](${site}/docs/index.md)
- [Supported agents](${site}/agents/index.md)
- [Guides](${site}/guides/)
- [What's new](${site}/whats-new/index.md)
- [llms.txt](${site}/llms.txt) — curated index of docs, agents, and releases
- [llms-full.txt](${site}/llms-full.txt) — concatenated Diri 2.0 documentation
- [Docs MCP server](${site}/mcp) — read-only Streamable HTTP MCP endpoint
- [MCP Server Card](${site}/.well-known/mcp/server-card.json) — machine-readable MCP server metadata
- [Source code](${repo}) — Apache-2.0
`;
}

export async function buildSite() {
  const docs = await buildDocs();
  const pages = await buildPages();
  const outputs = new Map([...docs.outputs, ...pages.outputs]);

  outputs.set('index.md', rootMarkdown());

  const agentEntries = pages.entries.filter(entry => entry.group === 'Agents');
  const releaseEntries = pages.entries.filter(entry => entry.group === 'Releases');
  const releasesV2 = releaseEntries.filter(entry => /^\/whats-new\/2\./.test(entry.url));
  const releasesV0 = releaseEntries.filter(entry => !/^\/whats-new\/2\./.test(entry.url));
  const legacyDocLines = (docs.legacyLlms || []).filter(line => line.startsWith('- '));

  const llms = [
    `# Diri\n\n> Diri is a free, open-source (Apache-2.0) native app for macOS, Linux, and Windows—with an iPhone companion app over Tailscale—that runs 21 coding agents (Claude Code, Codex, Gemini CLI, OpenCode, and others) side by side in chats and real terminals on your own accounts. Available in five UI languages (en, es, zh, ja, ko), opens in 80 ms, uses 114.5 MB GUI memory at rest (138.0 MB with daemon), and requires no Diri account and no hosted relay.\n\nOverview in Markdown: ${site}/index.md. Each page is available as Markdown at the URL below or via \`Accept: text/markdown\`. The Diri 2.0 docs are concatenated in ${site}/llms-full.txt. A read-only docs MCP server is at ${site}/mcp (server card: ${site}/.well-known/mcp/server-card.json).\n`,
    ...docs.llms,
  ];
  if (agentEntries.length) {
    llms.push(
      `\n## Agents\n`,
      `- [All supported agents](${site}/agents/index.md): Every coding agent you can run in Diri, and which work as chats or in a terminal.`,
      ...agentEntries.map(entry => `- [${entry.title}](${site}${entry.md || entry.url}): ${entry.description}`),
    );
  }
  if (releasesV2.length) {
    llms.push(
      `\n## Releases\n`,
      `- [All releases](${site}/whats-new/index.md): Changelog for Diri 2 and earlier versions.`,
      ...releasesV2.map(entry => `- [${entry.title}](${site}${entry.md || entry.url}): ${entry.description}`),
    );
  }
  const optional = [
    `\n## Optional\n`,
    `- [Guides](${site}/guides/): Short walkthroughs with screenshots.`,
    ...releasesV0.map(entry => `- [${entry.title}](${site}${entry.md || entry.url}): ${entry.description}`),
    ...legacyDocLines,
    `- [Source code](${repo}): Apache-2.0.`,
  ];
  outputs.set('llms.txt', [...llms, ...optional].join('\n') + '\n');
  outputs.set('llms-full.txt', `# Diri documentation\n${docs.full}\n`);

  // Sitemap: hand-written pages stay as listed; generated sections are rebuilt (2.0 only).
  const generated = /\/(docs|agents|compare|whats-new)\//;
  const sitemap = await readFile(resolve(root, 'sitemap.xml'), 'utf8');
  const kept = sitemap.split('\n').filter(line => line.includes('<url>') && !generated.test(line));
  const fresh = [...docs.urls, ...pages.urls]
    .filter(url => !url.startsWith('/docs/1.0/'))
    .map(url => `  <url><loc>${site}${url}</loc><lastmod>${today}</lastmod></url>`);
  outputs.set('sitemap.xml', `<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n${[...kept, ...fresh].join('\n')}\n</urlset>\n`);

  const cards = [...docs.cards, ...pages.cards].map(card => ({ key: ogKey(card.url), ...card }));
  outputs.set('og/cards.json', JSON.stringify(cards.map(card => ({ ...card, hash: cardHash(card) })), null, 2) + '\n');

  const htmlPages = [...outputs.keys()].filter(file => file.endsWith('.html'));
  return { outputs, htmlPages, cards };
}

export const sitePages = async () => (await buildSite()).htmlPages;

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const { outputs, cards } = await buildSite();
  if (process.argv.includes('--check')) {
    const stale = [];
    for (const [file, content] of outputs) if (await readFile(resolve(root, file), 'utf8').catch(() => null) !== content) stale.push(file);
    if (stale.length) { console.error(`Generated pages are stale, run \`npm run docs\`:\n  ${stale.join('\n  ')}`); process.exit(1); }
    const rendered = JSON.parse(await readFile(resolve(root, 'og/rendered.json'), 'utf8').catch(() => '{}'));
    const undrawn = cards.filter(card => rendered[card.key] !== cardHash(card)).map(card => card.key);
    if (undrawn.length) { console.error(`Share cards are stale, run \`npm run og\` (needs Chrome):\n  ${undrawn.join('\n  ')}`); process.exit(1); }
    console.log(`Generated pages up to date (${outputs.size} files, ${cards.length} share cards).`);
  } else {
    for (const dir of ['docs', 'agents', 'compare']) await rm(resolve(root, dir), { recursive: true, force: true });
    for (const [file, content] of outputs) {
      await mkdir(dirname(resolve(root, file)), { recursive: true });
      await writeFile(resolve(root, file), content);
    }
    console.log(`Wrote ${outputs.size} files. Run \`npm run og\` if share cards changed.`);
  }
}
