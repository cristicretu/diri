import { createExecutionContext, waitOnExecutionContext } from "cloudflare:test";
import { env } from "cloudflare:workers";
import { afterEach, describe, expect, it, vi } from "vitest";
import worker from "../src/index";
import { DESKTOP_FEED, FRESH_MS, handleLatest, type LatestDeps, MAC_FEED, parseAppcast, parseDesktopFeed } from "../src/latest";
import { BASE } from "./helpers";

const T0 = 1_797_000_000_000;

function appcast(...items: string[]): string {
  return `<?xml version="1.0"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>Diri Odin</title>${items.join("")}</channel></rss>`;
}

function item(version: string, build: string, extra = ""): string {
  return `<item><title>diri ${version}</title><sparkle:version>${build}</sparkle:version><sparkle:shortVersionString>${version}</sparkle:shortVersionString>${extra}<enclosure url="https://github.com/cristicretu/diri/releases/download/odin-v${version}/diri-${version}-mac.zip" sparkle:edSignature="x" length="1" type="application/octet-stream"/></item>`;
}

function desktop(version: string): string {
  return JSON.stringify({ schema: 1, product: "diri", version, tag: `odin-v${version}`, builds: [] });
}

/** A fake GitHub: what each feed answers, and how often it was asked. */
function github(feeds: { mac?: string | number | Error; desktop?: string | number | Error }) {
  const calls: string[] = [];
  const fetch = async (input: string): Promise<Response> => {
    calls.push(input);
    const v = input === MAC_FEED ? feeds.mac : input === DESKTOP_FEED ? feeds.desktop : 404;
    if (v instanceof Error) throw v;
    if (typeof v === "number" || v === undefined) return new Response("nope", { status: typeof v === "number" ? v : 404 });
    return new Response(v);
  };
  return { calls, fetch, feeds };
}

async function harness(feeds: Parameters<typeof github>[0]) {
  const gh = github(feeds);
  const cache = await caches.open(`latest-${crypto.randomUUID()}`);
  let now = T0;
  const pending: Promise<unknown>[] = [];
  const deps: LatestDeps = { fetch: gh.fetch, cache, now: () => now, waitUntil: (p) => pending.push(p) };
  const get = async (path = "/latest", method = "GET") => {
    const res = await handleLatest(new Request(`${BASE}${path}`, { method }), deps);
    await Promise.all(pending.splice(0));
    return res;
  };
  return { gh, get, advance: (ms: number) => (now += ms) };
}

describe("/latest feeds", () => {
  it("reads the newest plain release from a Sparkle appcast", () => {
    const xml = appcast(
      item("2.0.0", "2026121101"),
      item("2.0.1", "2026121201", "<sparkle:deltas><enclosure sparkle:version=\"9999999999\" sparkle:shortVersionString=\"9.9.9\"/></sparkle:deltas>"),
      item("2.0.0 beta 9", "9999999999"),
    );
    expect(parseAppcast(xml)).toEqual({ version: "2.0.1", build: "2026121201" });
    const attrs = appcast(`<item><enclosure url="x" sparkle:version="205" sparkle:shortVersionString="2.0.5"/></item>`);
    expect(parseAppcast(attrs)).toEqual({ version: "2.0.5", build: "205" });
    expect(parseAppcast("<rss></rss>")).toBeNull();
    expect(parseAppcast("not xml")).toBeNull();
  });

  it("reads odin-release.json's version, and nothing else", () => {
    expect(parseDesktopFeed(desktop("2.0.1"))).toBe("2.0.1");
    expect(parseDesktopFeed(desktop("2.1.0-beta.3"))).toBe("2.1.0-beta.3");
    expect(parseDesktopFeed(JSON.stringify({ schema: 2, version: "2.0.1" }))).toBeNull();
    expect(parseDesktopFeed(JSON.stringify({ schema: 1, version: "latest" }))).toBeNull();
    expect(parseDesktopFeed("<html>")).toBeNull();
  });
});

describe("/latest", () => {
  it("answers the Mac and desktop versions", async () => {
    const h = await harness({ mac: appcast(item("2.0.1", "2026121201")), desktop: desktop("2.0.1") });
    const res = await h.get();
    expect(res.status).toBe(200);
    expect(res.headers.get("content-type")).toBe("application/json");
    expect(res.headers.get("cache-control")).toBe("public, max-age=60");
    expect(await res.json()).toEqual({ version: "2.0.1", build: "2026121201", desktop: "2.0.1" });
  });

  it("asks GitHub at most once a minute however many clients ask", async () => {
    const h = await harness({ mac: appcast(item("2.0.1", "2026121201")), desktop: desktop("2.0.1") });
    for (let i = 0; i < 50; i++) {
      expect((await h.get(i % 2 ? "/latest" : "/latest?x=1")).status).toBe(200);
      h.advance(1000); // 50 s in all
    }
    expect(h.gh.calls).toHaveLength(2); // one fetch of each feed

    h.gh.feeds.mac = appcast(item("2.0.1", "2026121201"), item("2.0.2", "2026121301"));
    expect(await (await h.get()).json()).toMatchObject({ version: "2.0.1" }); // still fresh
    h.advance(FRESH_MS);
    expect(await (await h.get()).json()).toMatchObject({ version: "2.0.2", build: "2026121301" });
    expect(h.gh.calls).toHaveLength(4);
  });

  it("keeps the last good answer while GitHub is down, and asks it once a minute", async () => {
    const h = await harness({ mac: appcast(item("2.0.1", "2026121201")), desktop: desktop("2.0.1") });
    await h.get();
    h.gh.feeds.mac = new Error("network");
    h.gh.feeds.desktop = 502;
    h.advance(FRESH_MS);
    for (let i = 0; i < 10; i++) {
      const res = await h.get();
      expect(res.status).toBe(200);
      expect(await res.json()).toEqual({ version: "2.0.1", build: "2026121201", desktop: "2.0.1" });
    }
    expect(h.gh.calls).toHaveLength(4);
  });

  it("never serves a feed it can't read", async () => {
    const h = await harness({ mac: appcast(item("2.0.1", "2026121201")), desktop: desktop("2.0.1") });
    await h.get();
    h.gh.feeds.mac = appcast(item("two", "x")); // garbage, not a downgrade or a guess
    h.gh.feeds.desktop = "{";
    h.advance(FRESH_MS);
    expect(await (await h.get()).json()).toEqual({ version: "2.0.1", build: "2026121201", desktop: "2.0.1" });
  });

  it("updates each feed on its own", async () => {
    const h = await harness({ mac: appcast(item("2.0.1", "2026121201")), desktop: desktop("2.0.1") });
    await h.get();
    h.gh.feeds.mac = appcast(item("2.0.2", "2026121301")); // the Mac release goes out first
    h.gh.feeds.desktop = 404;
    h.advance(FRESH_MS);
    expect(await (await h.get()).json()).toEqual({ version: "2.0.2", build: "2026121301", desktop: "2.0.1" });
  });

  it("is a 503 with nothing read yet, and still asks GitHub only once a minute", async () => {
    const h = await harness({ mac: 503, desktop: new Error("down") });
    for (let i = 0; i < 5; i++) {
      const res = await h.get();
      expect(res.status).toBe(503);
      expect(res.headers.get("cache-control")).toBe("no-store");
    }
    expect(h.gh.calls).toHaveLength(2);
    h.gh.feeds.mac = appcast(item("2.0.1", "2026121201"));
    h.advance(FRESH_MS);
    expect(await (await h.get()).json()).toEqual({ version: "2.0.1", build: "2026121201" }); // no desktop field: not a guess
  });

  it("answers only GET and HEAD", async () => {
    const h = await harness({ mac: appcast(item("2.0.1", "2026121201")), desktop: desktop("2.0.1") });
    expect((await h.get("/latest", "POST")).status).toBe(405);
    expect((await h.get("/latest", "HEAD")).status).toBe(200);
    expect(h.gh.calls).toHaveLength(2);
  });
});

describe("/latest route", () => {
  afterEach(() => vi.restoreAllMocks());

  it("is served by the Worker without touching D1", async () => {
    const spy = vi.spyOn(globalThis, "fetch").mockImplementation(async (input) => {
      const url = String(input instanceof Request ? input.url : input);
      if (url === MAC_FEED) return new Response(appcast(item("2.0.1", "2026121201")));
      if (url === DESKTOP_FEED) return new Response(desktop("2.0.1"));
      return new Response("unexpected", { status: 599 });
    });
    const prepare = vi.spyOn(env.DB, "prepare");
    const ctx = createExecutionContext();
    const res = await worker.fetch(new Request(`${BASE}/latest`), env, ctx);
    await waitOnExecutionContext(ctx);
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ version: "2.0.1", build: "2026121201", desktop: "2.0.1" });
    expect(spy.mock.calls.every(([input]) => [MAC_FEED, DESKTOP_FEED].includes(String(input)))).toBe(true);
    expect(prepare).not.toHaveBeenCalled();
  });
});
