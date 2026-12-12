// GET /latest: the newest Diri 2 (Odin) version, for the app's 15-minute update check
// (diri-odin/src/update_poll.odin). The app asks this instead of its feed so that thousands of
// copies asking every few minutes cost GitHub one fetch a minute per Cloudflare location. When
// the answer is newer than the running copy, the app runs its normal updater (Sparkle on macOS,
// updater_desktop.odin elsewhere), which reads the real feed and checks every signature itself.
//
// The answer comes from the same files the apps read on the `odin-latest` release
// (diri-odin/docs/cutover.md, "Release channels"; docs/releasing.md):
//
//   version, build   diri-appcast.xml, the Sparkle feed of the Mac app everyone has (2.x)
//   desktop          odin-release.json, the Linux and Windows feed
//
// They are published separately, so each has its own field: a Linux copy is never woken by a
// Mac release whose packages it can't have yet.
//
// Never a wrong version: a feed that can't be fetched or read leaves its field at the last value
// read, or out. Nothing at all yet is a 503. The request itself is not looked at beyond its
// method: no logging, no D1, nothing kept per client.

export const MAC_FEED = "https://github.com/cristicretu/diri/releases/download/odin-latest/diri-appcast.xml";
export const DESKTOP_FEED = "https://github.com/cristicretu/diri/releases/download/odin-latest/odin-release.json";

/** How long an answer is fresh, here and in the app's HTTP cache. */
export const FRESH_MS = 60_000;
/** How long the last good answer stays behind as the fallback. */
const KEEP_S = 7 * 24 * 60 * 60;
const FEED_TIMEOUT_MS = 5_000;
const MAX_FEED_BYTES = 1 << 20;

export interface Latest {
  version: string;
  build?: string;
  desktop?: string;
}

export interface LatestDeps {
  fetch: (input: string, init?: RequestInit) => Promise<Response>;
  cache: Cache;
  now: () => number;
  waitUntil: (p: Promise<unknown>) => void;
}

const SEMVER = /^\d{1,9}\.\d{1,9}\.\d{1,9}(?:-[0-9A-Za-z.-]{1,32})?$/;
const BUILD = /^\d{1,20}$/;

function field(item: string, name: string): string | null {
  const el = new RegExp(`<sparkle:${name}>\\s*([^<]*?)\\s*</sparkle:${name}>`).exec(item);
  if (el) return el[1];
  const attr = new RegExp(`\\ssparkle:${name}="([^"]*)"`).exec(item);
  return attr ? attr[1].trim() : null;
}

/** The newest release in a Sparkle appcast: the item with the highest build number. Items whose
 * version or build isn't plain (a beta's "2.0.0 beta 9") are skipped. */
export function parseAppcast(xml: string): { version: string; build: string } | null {
  let best: { version: string; build: bigint } | null = null;
  for (const m of xml.matchAll(/<item\b[^>]*>([\s\S]*?)<\/item>/g)) {
    const item = m[1].replace(/<sparkle:deltas>[\s\S]*?<\/sparkle:deltas>/g, "");
    const version = field(item, "shortVersionString");
    const build = field(item, "version");
    if (!version || !build || !SEMVER.test(version) || !BUILD.test(build)) continue;
    const n = BigInt(build);
    if (!best || n > best.build) best = { version, build: n };
  }
  return best ? { version: best.version, build: best.build.toString() } : null;
}

/** odin-release.json's version, the one updater_desktop.odin compares against. */
export function parseDesktopFeed(text: string): string | null {
  try {
    const feed = JSON.parse(text) as { schema?: unknown; version?: unknown };
    if (feed.schema !== 1 || typeof feed.version !== "string" || !SEMVER.test(feed.version)) return null;
    return feed.version;
  } catch {
    return null;
  }
}

async function fetchText(deps: LatestDeps, url: string): Promise<string | null> {
  try {
    const res = await deps.fetch(url, { redirect: "follow", signal: AbortSignal.timeout(FEED_TIMEOUT_MS) });
    if (!res.ok) return null;
    const text = await res.text();
    return text.length <= MAX_FEED_BYTES ? text : null;
  } catch {
    return null;
  }
}

interface Stored {
  latest: Latest | null;
  at: number; // when the feeds were last asked, ms
}

function cacheKey(request: Request): Request {
  return new Request(`${new URL(request.url).origin}/latest`); // the query string never splits it
}

async function load(deps: LatestDeps, key: Request): Promise<Stored | null> {
  const hit = await deps.cache.match(key);
  if (!hit) return null;
  try {
    return (await hit.json()) as Stored;
  } catch {
    return null;
  }
}

function store(deps: LatestDeps, key: Request, value: Stored): void {
  const res = new Response(JSON.stringify(value), {
    headers: { "content-type": "application/json", "cache-control": `max-age=${KEEP_S}` },
  });
  deps.waitUntil(deps.cache.put(key, res));
}

/** Both feeds, each falling back to what was read before. */
async function refresh(deps: LatestDeps, prev: Latest | null): Promise<Latest | null> {
  const [xml, json] = await Promise.all([fetchText(deps, MAC_FEED), fetchText(deps, DESKTOP_FEED)]);
  const mac = xml === null ? null : parseAppcast(xml);
  const desktop = json === null ? null : parseDesktopFeed(json);
  const version = mac?.version ?? prev?.version;
  if (!version) return null;
  const out: Latest = { version };
  const build = mac ? mac.build : prev?.build;
  if (build) out.build = build;
  const desk = desktop ?? prev?.desktop;
  if (desk) out.desktop = desk;
  return out;
}

function answer(latest: Latest | null, maxAgeS: number): Response {
  if (!latest) {
    return new Response(JSON.stringify({ error: "unavailable" }), {
      status: 503,
      headers: { "content-type": "application/json", "cache-control": "no-store", "retry-after": "60" },
    });
  }
  return new Response(JSON.stringify(latest), {
    headers: { "content-type": "application/json", "cache-control": `public, max-age=${maxAgeS}` },
  });
}

export async function handleLatest(request: Request, deps: LatestDeps): Promise<Response> {
  if (request.method !== "GET" && request.method !== "HEAD") {
    return new Response(JSON.stringify({ error: "method_not_allowed" }), {
      status: 405,
      headers: { "content-type": "application/json", allow: "GET, HEAD" },
    });
  }
  const key = cacheKey(request);
  const now = deps.now();
  const stored = await load(deps, key);
  if (stored && now - stored.at < FRESH_MS) {
    const left = Math.max(1, Math.ceil((FRESH_MS - (now - stored.at)) / 1000));
    return answer(stored.latest, left);
  }
  // Due: ask GitHub. A failure is stored too, so a GitHub outage still costs it one request a
  // minute here rather than one per client.
  const latest = await refresh(deps, stored?.latest ?? null);
  store(deps, key, { latest, at: now });
  return answer(latest, FRESH_MS / 1000);
}
