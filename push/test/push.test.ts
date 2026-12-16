import { env } from "cloudflare:workers";
import { beforeAll, beforeEach, describe, expect, it } from "vitest";
import { collapseId, JWT_LIFETIME_MS, resetJwtCache } from "../src/apns";
import { createHandler, type Env, MAX_BODY_BYTES, SENDS_PER_MINUTE } from "../src/index";

const BASE = "https://push.test";

interface Captured {
  url: string;
  headers: Record<string, string>;
  body: unknown;
}

let pem = "";
let publicKey: CryptoKey;

function b64(bytes: ArrayBuffer): string {
  let binary = "";
  for (const b of new Uint8Array(bytes)) binary += String.fromCharCode(b);
  return btoa(binary);
}

function fromB64url(s: string): Uint8Array {
  const padded = s.replace(/-/g, "+").replace(/_/g, "/") + "===".slice((s.length + 3) % 4);
  const binary = atob(padded);
  return Uint8Array.from(binary, (c) => c.charCodeAt(0));
}

beforeAll(async () => {
  const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, [
    "sign",
    "verify",
  ])) as CryptoKeyPair;
  const der = (await crypto.subtle.exportKey("pkcs8", pair.privateKey)) as ArrayBuffer;
  pem = `-----BEGIN PRIVATE KEY-----\n${b64(der).replace(/(.{64})/g, "$1\n")}\n-----END PRIVATE KEY-----\n`;
  publicKey = pair.publicKey;
});

beforeEach(() => resetJwtCache());

function setup(apns: (c: Captured) => Response = () => new Response(null, { status: 200 })) {
  const calls: Captured[] = [];
  let now = 1_800_000_000_000;
  const handler = createHandler({
    fetch: async (input, init) => {
      const headers: Record<string, string> = {};
      new Headers(init?.headers).forEach((v, k) => {
        headers[k] = v;
      });
      const captured = { url: String(input), headers, body: JSON.parse(String(init?.body)) };
      calls.push(captured);
      return apns(captured);
    },
    now: () => now,
  });
  const testEnv: Env = { ...(env as unknown as Env), APNS_KEY_P8: pem };
  return {
    calls,
    advance: (ms: number) => {
      now += ms;
    },
    call: (path: string, init: RequestInit = {}, e: Env = testEnv) => handler(new Request(`${BASE}${path}`, init), e),
    env: testEnv,
  };
}

function post(body: unknown, secret?: string): RequestInit {
  const headers: Record<string, string> = { "content-type": "application/json" };
  if (secret) headers.authorization = `Bearer ${secret}`;
  return { method: "POST", headers, body: typeof body === "string" ? body : JSON.stringify(body) };
}

function newToken(): string {
  const bytes = crypto.getRandomValues(new Uint8Array(32));
  return [...bytes].map((b) => b.toString(16).padStart(2, "0")).join("");
}

async function register(t: ReturnType<typeof setup>, token = newToken(), pushEnv = "production") {
  const res = await t.call("/v1/devices", post({ token, env: pushEnv }));
  expect(res.status).toBe(200);
  const body = (await res.json()) as { push_id: string; secret: string };
  return { ...body, token };
}

const message = (pushId: string, extra: Record<string, unknown> = {}) => ({
  push_id: pushId,
  session_id: "dt46b406a1725f4860",
  title: "Fix the reader",
  body: "Wants to run a command",
  kind: "needs_input",
  ...extra,
});

async function rowCount(pushId: string): Promise<number> {
  const row = await env.DB.prepare("SELECT COUNT(*) AS n FROM devices WHERE push_id = ?").bind(pushId).first<{ n: number }>();
  return row?.n ?? 0;
}

describe("register", () => {
  it("returns a push id and secret and stores only the secret's hash", async () => {
    const t = setup();
    const { push_id, secret, token } = await register(t);
    expect(push_id).toMatch(/^[A-Za-z0-9_-]{22}$/);
    expect(secret).toMatch(/^[A-Za-z0-9_-]{43}$/);
    const row = await env.DB.prepare("SELECT * FROM devices WHERE push_id = ?").bind(push_id).first<Record<string, unknown>>();
    expect(row?.token).toBe(token);
    expect(row?.env).toBe("production");
    expect(row?.secret_hash).toMatch(/^[0-9a-f]{64}$/);
    expect(JSON.stringify(row)).not.toContain(secret);
  });

  it("replaces an earlier registration of the same token", async () => {
    const t = setup();
    const first = await register(t);
    const second = await register(t, first.token.toUpperCase(), "sandbox");
    expect(await rowCount(first.push_id)).toBe(0);
    expect(await rowCount(second.push_id)).toBe(1);
  });

  it("refuses bad tokens and envs", async () => {
    const t = setup();
    expect((await t.call("/v1/devices", post({ token: "abc", env: "production" }))).status).toBe(400);
    expect((await t.call("/v1/devices", post({ token: "z".repeat(64), env: "production" }))).status).toBe(400);
    expect((await t.call("/v1/devices", post({ token: newToken(), env: "staging" }))).status).toBe(400);
  });
});

describe("send", () => {
  it("posts the exact APNs request", async () => {
    const t = setup();
    const { push_id, secret, token } = await register(t);
    const res = await t.call("/v1/send", post(message(push_id, { approval_id: "appr:12.3" }), secret));
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ ok: true });
    expect(t.calls).toHaveLength(1);
    const [c] = t.calls;
    expect(c.url).toBe(`https://apns.test/3/device/${token}`);
    expect(c.headers["apns-topic"]).toBe("dev.dirijor.ios");
    expect(c.headers["apns-push-type"]).toBe("alert");
    expect(c.headers["apns-priority"]).toBe("10");
    expect(c.headers["apns-collapse-id"]).toBe(await collapseId("dt46b406a1725f4860", "appr:12.3"));
    expect(c.headers["apns-collapse-id"]).toMatch(/^[0-9a-f]{32}$/);
    expect(c.headers.authorization).toMatch(/^bearer [\w-]+\.[\w-]+\.[\w-]+$/);
    expect(c.body).toEqual({
      aps: {
        alert: { title: "Fix the reader", body: "Wants to run a command" },
        sound: "default",
        "thread-id": "dt46b406a1725f4860",
        category: "DIRI_APPROVAL",
        "interruption-level": "time-sensitive",
      },
      session_id: "dt46b406a1725f4860",
      approval_id: "appr:12.3",
    });
  });

  it("uses DIRI_SESSION and no approval_id without an approval", async () => {
    const t = setup();
    const { push_id, secret } = await register(t);
    await t.call("/v1/send", post(message(push_id, { kind: "finished" }), secret));
    const body = t.calls[0].body as { aps: { category: string }; approval_id?: string };
    expect(body.aps.category).toBe("DIRI_SESSION");
    expect(body.approval_id).toBeUndefined();
  });

  it("gives a summary a different collapse id from the actionable push for the same session", async () => {
    const t = setup();
    const { push_id, secret } = await register(t);
    await t.call("/v1/send", post(message(push_id, { approval_id: "codex-1@3" }), secret));
    await t.call("/v1/send", post(message(push_id), secret));
    const [actionable, summary] = t.calls.map((c) => c.headers["apns-collapse-id"]);
    expect(actionable).toMatch(/^[0-9a-f]{32}$/);
    expect(summary).toMatch(/^[0-9a-f]{32}$/);
    expect(actionable).not.toBe(summary);
    const long = "x".repeat(128);
    await t.call("/v1/send", post(message(push_id, { session_id: long, approval_id: "a" }), secret));
    await t.call("/v1/send", post(message(push_id, { session_id: long }), secret));
    const [longActionable, longSummary] = t.calls.slice(2).map((c) => c.headers["apns-collapse-id"]);
    expect(longActionable).toHaveLength(32);
    expect(longActionable).not.toBe(longSummary);
  });

  it("accepts remote terminal session ids", async () => {
    const t = setup();
    const { push_id, secret } = await register(t);
    const res = await t.call("/v1/send", post(message(push_id, { session_id: "r:0123456789ab" }), secret));
    expect(res.status).toBe(200);
    expect((t.calls[0].body as { session_id: string }).session_id).toBe("r:0123456789ab");
  });

  it("signs a valid ES256 provider token with the key id and team", async () => {
    const t = setup();
    const { push_id, secret } = await register(t);
    await t.call("/v1/send", post(message(push_id), secret));
    const jwt = t.calls[0].headers.authorization.slice("bearer ".length);
    const [h, c, s] = jwt.split(".");
    expect(JSON.parse(new TextDecoder().decode(fromB64url(h)))).toEqual({ alg: "ES256", kid: "TESTKEY123" });
    expect(JSON.parse(new TextDecoder().decode(fromB64url(c)))).toEqual({ iss: "TESTTEAM12", iat: 1_800_000_000 });
    const ok = await crypto.subtle.verify(
      { name: "ECDSA", hash: "SHA-256" },
      publicKey,
      fromB64url(s),
      new TextEncoder().encode(`${h}.${c}`),
    );
    expect(ok).toBe(true);
  });

  it("reuses the provider token and refreshes it after 40 minutes", async () => {
    const t = setup();
    const { push_id, secret } = await register(t);
    await t.call("/v1/send", post(message(push_id), secret));
    t.advance(JWT_LIFETIME_MS - 1000);
    await t.call("/v1/send", post(message(push_id), secret));
    t.advance(2000);
    await t.call("/v1/send", post(message(push_id), secret));
    const tokens = t.calls.map((c) => c.headers.authorization);
    expect(tokens[0]).toBe(tokens[1]);
    expect(tokens[2]).not.toBe(tokens[1]);
  });

  it("sends sandbox devices to the sandbox host by default", async () => {
    const t = setup();
    const { push_id, secret, token } = await register(t, newToken(), "sandbox");
    const e = { ...t.env, APNS_ORIGIN: undefined };
    await t.call("/v1/send", post(message(push_id), secret), e);
    expect(t.calls[0].url).toBe(`https://api.sandbox.push.apple.com/3/device/${token}`);
  });

  it("answers 404 the same for a wrong secret and an unknown device", async () => {
    const t = setup();
    const { push_id } = await register(t);
    const wrong = await t.call("/v1/send", post(message(push_id), "x".repeat(43)));
    const unknown = await t.call("/v1/send", post(message("A".repeat(22)), "x".repeat(43)));
    const missing = await t.call("/v1/send", post(message(push_id)));
    for (const res of [wrong, unknown, missing]) {
      expect(res.status).toBe(404);
      expect(await res.json()).toEqual({ error: "not_found" });
    }
    expect(t.calls).toHaveLength(0);
  });

  it("deletes the device when APNs says the token is gone", async () => {
    for (const reply of [
      () => new Response(JSON.stringify({ reason: "Unregistered" }), { status: 410 }),
      () => new Response(JSON.stringify({ reason: "BadDeviceToken" }), { status: 400 }),
      () => new Response(JSON.stringify({ reason: "DeviceTokenNotForTopic" }), { status: 400 }),
    ]) {
      const t = setup(reply);
      const { push_id, secret } = await register(t);
      const res = await t.call("/v1/send", post(message(push_id), secret));
      expect(res.status).toBe(410);
      expect(await res.json()).toEqual({ gone: true });
      expect(await rowCount(push_id)).toBe(0);
    }
  });

  it("reports other APNs failures as 502 and keeps the device", async () => {
    const t = setup(() => new Response(JSON.stringify({ reason: "TooManyRequests" }), { status: 429 }));
    const { push_id, secret } = await register(t);
    const res = await t.call("/v1/send", post(message(push_id), secret));
    expect(res.status).toBe(502);
    expect(await res.json()).toEqual({ error: "apns", detail: "TooManyRequests" });
    expect(await rowCount(push_id)).toBe(1);
  });

  it("limits each device to 30 sends a minute", async () => {
    const t = setup();
    const { push_id, secret } = await register(t);
    for (let i = 0; i < SENDS_PER_MINUTE; i++) {
      expect((await t.call("/v1/send", post(message(push_id), secret))).status).toBe(200);
    }
    expect((await t.call("/v1/send", post(message(push_id), secret))).status).toBe(429);
    t.advance(60_000);
    expect((await t.call("/v1/send", post(message(push_id), secret))).status).toBe(200);
    expect(t.calls).toHaveLength(SENDS_PER_MINUTE + 1);
  });

  it("validates the message", async () => {
    const t = setup();
    const { push_id, secret } = await register(t);
    for (const bad of [
      { session_id: "a b" },
      { session_id: "x".repeat(129) },
      { title: "t".repeat(121) },
      { body: "b".repeat(241) },
      { body: "line\u0000" },
      { kind: "other" },
      { approval_id: "bad id" },
    ]) {
      expect((await t.call("/v1/send", post(message(push_id, bad), secret))).status).toBe(400);
    }
    expect((await t.call("/v1/send", post(message(push_id, { title: "é".repeat(120) }), secret))).status).toBe(200);
  });

  it("answers 503 until the APNs secrets are set", async () => {
    const t = setup();
    const { push_id, secret } = await register(t);
    const res = await t.call("/v1/send", post(message(push_id), secret), { ...t.env, APNS_KEY_P8: undefined });
    expect(res.status).toBe(503);
  });
});

describe("unregister", () => {
  it("deletes the device with its secret only", async () => {
    const t = setup();
    const { push_id, secret } = await register(t);
    const bearer = (s: string) => ({ method: "DELETE", headers: { authorization: `Bearer ${s}` } });
    expect((await t.call(`/v1/devices/${push_id}`, bearer("y".repeat(43)))).status).toBe(404);
    expect(await rowCount(push_id)).toBe(1);
    expect((await t.call(`/v1/devices/${push_id}`, bearer(secret))).status).toBe(204);
    expect(await rowCount(push_id)).toBe(0);
    expect((await t.call(`/v1/devices/${push_id}`, bearer(secret))).status).toBe(404);
  });
});

describe("requests", () => {
  it("caps bodies at 4 KiB", async () => {
    const t = setup();
    const big = JSON.stringify({ token: newToken(), env: "production", pad: "x".repeat(MAX_BODY_BYTES) });
    expect((await t.call("/v1/devices", post(big))).status).toBe(413);
    const { push_id, secret } = await register(t);
    const bigSend = JSON.stringify({ ...message(push_id), pad: "x".repeat(MAX_BODY_BYTES) });
    expect((await t.call("/v1/send", post(bigSend, secret))).status).toBe(413);
  });

  it("stops reading a streamed body without a length once it passes 4 KiB", async () => {
    const t = setup();
    let pulled = 0;
    let cancelled = false;
    const chunk = new TextEncoder().encode("x".repeat(1024));
    const body = new ReadableStream<Uint8Array>({
      pull(controller) {
        pulled++;
        if (pulled > 100) controller.close();
        else controller.enqueue(chunk);
      },
      cancel() {
        cancelled = true;
      },
    });
    const res = await t.call("/v1/devices", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body,
      duplex: "half",
    } as RequestInit);
    expect(res.status).toBe(413);
    expect(cancelled).toBe(true);
    expect(pulled).toBeLessThan(10);
  });

  it("takes JSON only, and answers unknown paths and methods", async () => {
    const t = setup();
    const text = { method: "POST", headers: { "content-type": "text/plain" }, body: "{}" };
    expect((await t.call("/v1/devices", text)).status).toBe(400);
    expect((await t.call("/v1/devices", post("{not json"))).status).toBe(400);
    expect((await t.call("/v1/devices", post("[1]"))).status).toBe(400);
    expect((await t.call("/v1/devices", { method: "GET" })).status).toBe(405);
    expect((await t.call("/v1/send", { method: "GET" })).status).toBe(405);
    expect((await t.call("/v1/devices/abc", { method: "GET" })).status).toBe(405);
    expect((await t.call("/nope")).status).toBe(404);
  });
});
