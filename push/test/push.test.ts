// Run with `node --test test/*.test.ts` (Node 24 strips the types; no dependencies).

import assert from "node:assert/strict";
import { beforeEach, test } from "node:test";

import {
  createHandler,
  type Env,
  JWT_LIFETIME_MS,
  MAX_BODY_BYTES,
  type RateLimiter,
  resetJwtCache,
} from "../src/index.ts";

const ORIGIN = "https://push.diri.sh";
const TOKEN = "a".repeat(64);
const TOKEN_UPPER = "A".repeat(64);

let keyPem = "";
let publicKey: CryptoKey;

async function ensureKey(): Promise<void> {
  if (keyPem) return;
  const pair = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  publicKey = pair.publicKey;
  const der = new Uint8Array(await crypto.subtle.exportKey("pkcs8", pair.privateKey));
  let binary = "";
  for (const b of der) binary += String.fromCharCode(b);
  const b64 = btoa(binary).match(/.{1,64}/g)!.join("\n");
  keyPem = `-----BEGIN PRIVATE KEY-----\n${b64}\n-----END PRIVATE KEY-----`;
}

function makeLimiter(limit: number): RateLimiter & { counts: Map<string, number> } {
  const counts = new Map<string, number>();
  return {
    counts,
    async limit({ key }) {
      const next = (counts.get(key) ?? 0) + 1;
      counts.set(key, next);
      return { success: next <= limit };
    },
  };
}

async function baseEnv(overrides: Partial<Env> = {}): Promise<Env> {
  await ensureKey();
  return {
    IP_RATE_LIMITER: makeLimiter(60),
    TOKEN_RATE_LIMITER: makeLimiter(30),
    APNS_TOPIC: "dev.dirijor.ios",
    APNS_KEY_P8: keyPem,
    APNS_KEY_ID: "KEY1234567",
    APNS_TEAM_ID: "A56RVNJ69X",
    ...overrides,
  };
}

function post(body: unknown, headers: Record<string, string> = {}): Request {
  return new Request(`${ORIGIN}/v1/send`, {
    method: "POST",
    headers: {
      "content-type": "application/json",
      "cf-connecting-ip": "203.0.113.10",
      ...headers,
    },
    body: typeof body === "string" ? body : JSON.stringify(body),
  });
}

function b64urlDecode(s: string): Uint8Array {
  const padded = s.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (s.length % 4)) % 4);
  const bin = atob(padded);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

beforeEach(() => {
  resetJwtCache();
});

test("healthz answers 200 ok; unknown paths answer 404; non-POST on /v1/send answers 405", async () => {
  const env = await baseEnv();
  const handle = createHandler({ fetch: async () => new Response(), now: () => 1_700_000_000_000 });

  const hz = await handle(new Request(`${ORIGIN}/healthz`), env);
  assert.equal(hz.status, 200);
  assert.deepEqual(await hz.json(), { ok: true });

  for (const path of ["/", "/v1/devices", "/v1/devices/abc"]) {
    const res = await handle(new Request(`${ORIGIN}${path}`, { method: "POST" }), env);
    assert.equal(res.status, 404, path);
  }

  const wrongMethod = await handle(new Request(`${ORIGIN}/v1/send`, { method: "GET" }), env);
  assert.equal(wrongMethod.status, 405);
});

test("sends exact APNs headers, active interruption-level, and ES256 JWT to production and sandbox", async () => {
  const env = await baseEnv();
  const seen: { url: string; headers: Headers; body: Record<string, unknown> }[] = [];
  const now = 1_700_000_000_000;
  const handle = createHandler({
    fetch: async (url, init) => {
      seen.push({
        url,
        headers: new Headers(init?.headers),
        body: JSON.parse(String(init?.body)) as Record<string, unknown>,
      });
      return new Response(null, { status: 200 });
    },
    now: () => now,
  });

  // Production approval notification (uppercase token normalized to lowercase).
  const res1 = await handle(
    post({
      token: TOKEN_UPPER,
      sandbox: false,
      session_id: "r:0123456789ab",
      title: "Claude Code · storefront",
      body: "Needs your input",
      approval_id: "codex-1@1700000000001",
    }),
    env,
  );
  assert.equal(res1.status, 200);
  assert.deepEqual(await res1.json(), { ok: true });
  assert.equal(seen.length, 1);
  assert.equal(seen[0].url, `https://api.push.apple.com/3/device/${TOKEN}`);
  assert.equal(seen[0].headers.get("apns-topic"), "dev.dirijor.ios");
  assert.equal(seen[0].headers.get("apns-push-type"), "alert");
  assert.equal(seen[0].headers.get("apns-priority"), "10");
  assert.match(seen[0].headers.get("apns-collapse-id") ?? "", /^[0-9a-f]{32}$/);
  assert.deepEqual(seen[0].body, {
    aps: {
      alert: { title: "Claude Code · storefront", body: "Needs your input" },
      sound: "default",
      "thread-id": "r:0123456789ab",
      category: "DIRI_APPROVAL",
      "interruption-level": "active",
    },
    session_id: "r:0123456789ab",
    approval_id: "codex-1@1700000000001",
  });

  // Verify the ES256 JWT signature with the P-256 public key.
  const auth = seen[0].headers.get("authorization") ?? "";
  assert.ok(auth.startsWith("bearer "));
  const jwt = auth.slice("bearer ".length);
  const [h, p, s] = jwt.split(".");
  assert.deepEqual(JSON.parse(new TextDecoder().decode(b64urlDecode(h))), { alg: "ES256", kid: "KEY1234567" });
  assert.deepEqual(JSON.parse(new TextDecoder().decode(b64urlDecode(p))), {
    iss: "A56RVNJ69X",
    iat: Math.floor(now / 1000),
  });
  const okSig = await crypto.subtle.verify(
    { name: "ECDSA", hash: "SHA-256" },
    publicKey,
    b64urlDecode(s),
    new TextEncoder().encode(`${h}.${p}`),
  );
  assert.equal(okSig, true);

  // Sandbox summary notification (no approval_id -> DIRI_SESSION, different collapse id).
  const res2 = await handle(
    post({
      token: TOKEN,
      sandbox: true,
      session_id: "r:0123456789ab",
      title: "4 sessions need you",
      body: "Needs your input",
    }),
    env,
  );
  assert.equal(res2.status, 200);
  assert.equal(seen[1].url, `https://api.sandbox.push.apple.com/3/device/${TOKEN}`);
  assert.notEqual(seen[1].headers.get("apns-collapse-id"), seen[0].headers.get("apns-collapse-id"));
  assert.deepEqual(seen[1].body, {
    aps: {
      alert: { title: "4 sessions need you", body: "Needs your input" },
      sound: "default",
      "thread-id": "r:0123456789ab",
      category: "DIRI_SESSION",
      "interruption-level": "active",
    },
    session_id: "r:0123456789ab",
  });
});

test("reuses the ES256 JWT within lifetime and refreshes after 50 minutes", async () => {
  const env = await baseEnv();
  let clock = 1_700_000_000_000;
  const auths: string[] = [];
  const handle = createHandler({
    fetch: async (_url, init) => {
      auths.push(new Headers(init?.headers).get("authorization") ?? "");
      return new Response(null, { status: 200 });
    },
    now: () => clock,
  });

  const payload = { token: TOKEN, session_id: "s1", title: "Diri", body: "Needs your input" };
  await handle(post(payload), env);
  clock += JWT_LIFETIME_MS - 1_000;
  await handle(post(payload), env);
  assert.equal(auths[0], auths[1]);

  clock += 2_000;
  await handle(post(payload), env);
  assert.notEqual(auths[1], auths[2]);
});

test("maps APNs 410 and 400 BadDeviceToken/DeviceTokenNotForTopic/Unregistered to 410 gone", async () => {
  const env = await baseEnv();
  const payload = { token: TOKEN, session_id: "s1", title: "Diri", body: "Needs your input" };

  for (const [status, body] of [
    [410, '{"reason":"Unregistered"}'],
    [400, '{"reason":"BadDeviceToken"}'],
    [400, '{"reason":"DeviceTokenNotForTopic"}'],
    [400, '{"reason":"Unregistered"}'],
  ] as const) {
    const handle = createHandler({
      fetch: async () => new Response(body, { status }),
      now: () => 1_700_000_000_000,
    });
    const res = await handle(post(payload), env);
    assert.equal(res.status, 410, `${status} ${body}`);
    assert.deepEqual(await res.json(), { gone: true });
  }

  // Other APNs errors or network failure -> 502.
  const otherErr = createHandler({
    fetch: async () => new Response('{"reason":"TooManyRequests"}', { status: 429 }),
    now: () => 1_700_000_000_000,
  });
  const r502 = await otherErr(post(payload), env);
  assert.equal(r502.status, 502);
  assert.deepEqual(await r502.json(), { error: "apns", detail: "TooManyRequests" });

  const down = createHandler({
    fetch: async () => {
      throw new TypeError("network");
    },
    now: () => 1_700_000_000_000,
  });
  const rDown = await down(post(payload), env);
  assert.equal(rDown.status, 502);
  assert.deepEqual(await rDown.json(), { error: "apns", detail: "unreachable" });
});

test("enforces strict validation on token, sandbox, ids, text, content-type, and streamed 2 KiB cap", async () => {
  const env = await baseEnv();
  let fetched = 0;
  const handle = createHandler({
    fetch: async () => {
      fetched++;
      return new Response(null, { status: 200 });
    },
    now: () => 1_700_000_000_000,
  });

  const valid = { token: TOKEN, session_id: "s1", title: "Diri", body: "Needs your input" };

  // Non-JSON content type
  const plain = new Request(`${ORIGIN}/v1/send`, {
    method: "POST",
    headers: { "content-type": "text/plain" },
    body: JSON.stringify(valid),
  });
  assert.equal((await handle(plain, env)).status, 400);

  // Bad JSON / array
  assert.equal((await handle(post("not json"), env)).status, 400);
  assert.equal((await handle(post("[]"), env)).status, 400);

  // Bad fields
  const cases: [Record<string, unknown>, string][] = [
    [{ ...valid, token: "abcd" }, "bad_token"],
    [{ ...valid, token: "g".repeat(64) }, "bad_token"],
    [{ ...valid, token: "a".repeat(66) }, "bad_token"],
    [{ ...valid, sandbox: "true" }, "bad_sandbox"],
    [{ ...valid, session_id: "" }, "bad_session_id"],
    [{ ...valid, session_id: "bad id" }, "bad_session_id"],
    [{ ...valid, title: "" }, "bad_title"],
    [{ ...valid, title: "a".repeat(121) }, "bad_title"],
    [{ ...valid, title: "line\nbreak" }, "bad_title"],
    [{ ...valid, body: "" }, "bad_body"],
    [{ ...valid, body: "b".repeat(241) }, "bad_body"],
    [{ ...valid, body: "nul\u0000byte" }, "bad_body"],
    [{ ...valid, approval_id: "bad id" }, "bad_approval_id"],
  ];
  for (const [payload, code] of cases) {
    const res = await handle(post(payload), env);
    assert.equal(res.status, 400, code);
    assert.deepEqual(await res.json(), { error: code });
  }

  // Streamed body over 2 KiB cap (no content-length header) is cancelled early and answers 413.
  let cancelled = false;
  let chunks = 0;
  const stream = new ReadableStream<Uint8Array>({
    pull(controller) {
      chunks++;
      controller.enqueue(new Uint8Array(600).fill(0x20));
    },
    cancel() {
      cancelled = true;
    },
  });
  const big = new Request(`${ORIGIN}/v1/send`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: stream,
    // @ts-expect-error Node fetch requires duplex for streamed Request bodies
    duplex: "half",
  });
  const rBig = await handle(big, env);
  assert.equal(rBig.status, 413);
  assert.equal(cancelled, true);
  assert.ok(chunks <= Math.ceil(MAX_BODY_BYTES / 600) + 1);
  assert.equal(fetched, 0);
});

test("enforces both IP and hashed-token rate limits and fails closed when unconfigured", async () => {
  const ipLimiter = makeLimiter(2);
  const tokenLimiter = makeLimiter(1);
  const env = await baseEnv({ IP_RATE_LIMITER: ipLimiter, TOKEN_RATE_LIMITER: tokenLimiter });
  const handle = createHandler({
    fetch: async () => new Response(null, { status: 200 }),
    now: () => 1_700_000_000_000,
  });

  const base = { token: TOKEN, session_id: "s1", title: "Diri", body: "Needs your input" };
  assert.equal((await handle(post(base), env)).status, 200);
  // Same token hits token limiter (and key is sha256 hex, never the raw token).
  assert.equal((await handle(post(base), env)).status, 429);
  assert.equal(tokenLimiter.counts.has(TOKEN), false);
  for (const k of tokenLimiter.counts.keys()) assert.match(k, /^[0-9a-f]{64}$/);
  // Third request from same IP hits IP limiter before parsing JSON.
  assert.equal((await handle(post({ ...base, token: "b".repeat(64) }), env)).status, 429);

  // Missing APNs secrets -> 503.
  const noApns = await baseEnv({ APNS_KEY_P8: "" });
  assert.equal((await handle(post(base), noApns)).status, 503);

  // Missing rate limiter binding -> fails closed 503.
  const noLimiter = await baseEnv({ IP_RATE_LIMITER: undefined });
  assert.equal((await handle(post(base), noLimiter)).status, 503);
});
