// Diri stateless APNs signer: signs and forwards "a session needs you"
// notifications from a user's Mac to Apple Push Notification service.
// Zero database, zero KV, zero R2, zero npm dependencies. See README.md.

export interface RateLimiter {
  limit(options: { key: string }): Promise<{ success: boolean }>;
}

export interface Env {
  IP_RATE_LIMITER?: RateLimiter;
  TOKEN_RATE_LIMITER?: RateLimiter;
  /** Bundle id the iPhone app ships under. */
  APNS_TOPIC?: string;
  /** Secrets. Unset means sends answer 503 until the owner adds them. */
  APNS_KEY_P8?: string;
  APNS_KEY_ID?: string;
  APNS_TEAM_ID?: string;
  /** Tests only: replaces api.push.apple.com / api.sandbox.push.apple.com. */
  APNS_ORIGIN?: string;
}

export interface Deps {
  fetch: (input: string, init?: RequestInit) => Promise<Response>;
  now: () => number;
}

export const MAX_BODY_BYTES = 2048;
/** APNs wants a token no older than 60 min and refreshed no more than every 20 min. */
export const JWT_LIFETIME_MS = 50 * 60 * 1000;

const TOKEN_RE = /^[0-9a-fA-F]{64}$/;
const SESSION_ID_RE = /^[A-Za-z0-9_:-]{1,128}$/;
const APPROVAL_ID_RE = /^[A-Za-z0-9_.:@-]{1,128}$/;
const CONTROL_RE = /[\u0000-\u001f\u007f]/;

interface CachedJwt {
  key: string;
  token: string;
  issuedAt: number;
}

let cachedJwt: CachedJwt | null = null;

export function resetJwtCache(): void {
  cachedJwt = null;
}

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json", "cache-control": "no-store" },
  });
}

function error(status: number, code: string, detail?: string): Response {
  return json(detail ? { error: code, detail } : { error: code }, status);
}

function base64url(bytes: Uint8Array): string {
  let binary = "";
  for (const b of bytes) binary += String.fromCharCode(b);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

async function sha256Hex(text: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("");
}

function pemToDer(pem: string): Uint8Array {
  const body = pem
    .replace(/-----BEGIN [A-Z ]+-----/, "")
    .replace(/-----END [A-Z ]+-----/, "")
    .replace(/\s+/g, "");
  const binary = atob(body);
  const der = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) der[i] = binary.charCodeAt(i);
  return der;
}

async function providerToken(env: Env, now: number): Promise<string> {
  const pem = env.APNS_KEY_P8 ?? "";
  const keyId = env.APNS_KEY_ID ?? "";
  const teamId = env.APNS_TEAM_ID ?? "";
  const cacheKey = `${keyId}:${teamId}:${await sha256Hex(pem)}`;
  if (cachedJwt && cachedJwt.key === cacheKey && now - cachedJwt.issuedAt < JWT_LIFETIME_MS) {
    return cachedJwt.token;
  }
  const key = await crypto.subtle.importKey(
    "pkcs8",
    pemToDer(pem),
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
  const enc = new TextEncoder();
  const header = base64url(enc.encode(JSON.stringify({ alg: "ES256", kid: keyId })));
  const claims = base64url(enc.encode(JSON.stringify({ iss: teamId, iat: Math.floor(now / 1000) })));
  const input = `${header}.${claims}`;
  // WebCrypto returns r||s, which is already the JOSE signature format.
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, enc.encode(input));
  const token = `${input}.${base64url(new Uint8Array(sig))}`;
  cachedJwt = { key: cacheKey, token, issuedAt: now };
  return token;
}

function validText(v: unknown, max: number): v is string {
  if (typeof v !== "string" || v.length === 0 || CONTROL_RE.test(v)) return false;
  let n = 0;
  for (const _ of v) if (++n > max) return false;
  return true;
}

// Stops reading, and cancels the stream, as soon as the body passes the cap.
async function readCapped(request: Request, cap: number): Promise<Uint8Array | null> {
  if (!request.body) return new Uint8Array();
  const reader = request.body.getReader();
  const out = new Uint8Array(cap);
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) return out.subarray(0, size);
    if (size + value.byteLength > cap) {
      await reader.cancel();
      return null;
    }
    out.set(value, size);
    size += value.byteLength;
  }
}

async function readJson(request: Request): Promise<{ ok: true; value: Record<string, unknown> } | { ok: false; response: Response }> {
  const type = request.headers.get("content-type") ?? "";
  if (!type.toLowerCase().startsWith("application/json")) return { ok: false, response: error(400, "json_only") };
  const declared = Number(request.headers.get("content-length") ?? 0);
  if (declared > MAX_BODY_BYTES) return { ok: false, response: error(413, "too_large") };
  const bytes = await readCapped(request, MAX_BODY_BYTES);
  if (!bytes) return { ok: false, response: error(413, "too_large") };
  let value: unknown;
  try {
    value = JSON.parse(new TextDecoder().decode(bytes));
  } catch {
    return { ok: false, response: error(400, "bad_json") };
  }
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    return { ok: false, response: error(400, "bad_json") };
  }
  return { ok: true, value: value as Record<string, unknown> };
}

async function checkLimit(limiter: RateLimiter | undefined, key: string): Promise<Response | null> {
  if (!limiter) return error(503, "rate_limit_unavailable");
  try {
    const res = await limiter.limit({ key });
    return res.success ? null : error(429, "rate_limited");
  } catch {
    return error(503, "rate_limit_unavailable");
  }
}

async function send(request: Request, env: Env, deps: Deps): Promise<Response> {
  const ipLimited = await checkLimit(env.IP_RATE_LIMITER, request.headers.get("cf-connecting-ip") || "unknown");
  if (ipLimited) return ipLimited;

  const body = await readJson(request);
  if (!body.ok) return body.response;
  const v = body.value;

  if (typeof v.token !== "string" || !TOKEN_RE.test(v.token)) return error(400, "bad_token");
  if (v.sandbox !== undefined && typeof v.sandbox !== "boolean") return error(400, "bad_sandbox");
  if (typeof v.session_id !== "string" || !SESSION_ID_RE.test(v.session_id)) return error(400, "bad_session_id");
  if (!validText(v.title, 120)) return error(400, "bad_title");
  if (!validText(v.body, 240)) return error(400, "bad_body");
  if (v.approval_id !== undefined && (typeof v.approval_id !== "string" || !APPROVAL_ID_RE.test(v.approval_id))) {
    return error(400, "bad_approval_id");
  }
  if (!env.APNS_KEY_P8 || !env.APNS_KEY_ID || !env.APNS_TEAM_ID) return error(503, "not_configured");

  const token = v.token.toLowerCase();
  const tokenLimited = await checkLimit(env.TOKEN_RATE_LIMITER, await sha256Hex(token));
  if (tokenLimited) return tokenLimited;

  const approvalId = typeof v.approval_id === "string" ? v.approval_id : undefined;
  const origin = env.APNS_ORIGIN ?? (v.sandbox ? "https://api.sandbox.push.apple.com" : "https://api.push.apple.com");
  const jwt = await providerToken(env, deps.now());
  const collapse = (await sha256Hex(`${v.session_id}\n${approvalId ?? "summary"}`)).slice(0, 32);

  const payload: Record<string, unknown> = {
    aps: {
      alert: { title: v.title, body: v.body },
      sound: "default",
      "thread-id": v.session_id,
      category: approvalId ? "DIRI_APPROVAL" : "DIRI_SESSION",
      "interruption-level": "active",
    },
    session_id: v.session_id,
  };
  if (approvalId) payload.approval_id = approvalId;

  let response: Response;
  try {
    response = await deps.fetch(`${origin}/3/device/${token}`, {
      method: "POST",
      headers: {
        authorization: `bearer ${jwt}`,
        "apns-topic": env.APNS_TOPIC || "dev.dirijor.ios",
        "apns-push-type": "alert",
        "apns-priority": "10",
        "apns-collapse-id": collapse,
        "content-type": "application/json",
      },
      body: JSON.stringify(payload),
    });
  } catch {
    return error(502, "apns", "unreachable");
  }

  if (response.status === 200) {
    await response.body?.cancel();
    return json({ ok: true });
  }
  let reason = "";
  try {
    const parsed = (await response.json()) as { reason?: unknown };
    if (typeof parsed.reason === "string") reason = parsed.reason.slice(0, 64);
  } catch {
    reason = "";
  }
  if (
    response.status === 410 ||
    (response.status === 400 && (reason === "BadDeviceToken" || reason === "DeviceTokenNotForTopic" || reason === "Unregistered"))
  ) {
    return json({ gone: true }, 410);
  }
  return error(502, "apns", reason || `status_${response.status}`);
}

export function createHandler(deps: Deps) {
  return async (request: Request, env: Env): Promise<Response> => {
    const path = new URL(request.url).pathname;
    if (path === "/healthz") return json({ ok: true });
    if (path === "/v1/send") {
      return request.method === "POST" ? send(request, env, deps) : error(405, "method_not_allowed");
    }
    return error(404, "not_found");
  };
}

const handle = createHandler({ fetch: (input, init) => fetch(input, init), now: Date.now });

export default {
  fetch: (request: Request, env: Env) => handle(request, env),
};
