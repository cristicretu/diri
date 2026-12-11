// Puts the icons inside the CSS and HTML that use them. As separate files they arrive after the text and flash on every page.
import { readFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const seen = new Map();
const dataUri = path => {
  if (!seen.has(path)) {
    const svg = readFileSync(resolve(root, '.' + path), 'utf8').trim().replace(/\s+/g, ' ').replace(/"/g, "'");
    seen.set(path, `data:image/svg+xml,${svg.replace(/[%#<>']/g, c => `%${c.charCodeAt(0).toString(16).toUpperCase()}`)}`);
  }
  return seen.get(path);
};
export const inlineIcons = text => text.replace(/--icon:\s*url\('(\/assets\/(?:icons|brand)\/[\w-]+\.svg)'\)/g, (_, path) => `--icon:url('${dataUri(path)}')`);

// Pages may be reused for a minute, so one fetched on hover opens without asking again.
// Browsers with speculation rules go further and draw the page before the click.
export const PAGE_CACHE = 'public, max-age=60, stale-while-revalidate=600';
export const ASSET_CACHE = 'public, max-age=3600, stale-while-revalidate=604800';
export const SPECULATION = { prerender: [{ where: { and: [{ href_matches: '/*' }, ...['md', 'txt', 'xml', 'json'].map(ext => ({ not: { href_matches: `/*.${ext}` } }))] }, eagerness: 'moderate' }] };
