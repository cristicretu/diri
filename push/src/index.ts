// Diri push relay: the phone registers its APNs device token, the Mac sends
// "a session needs you" through it. See README.md for the contract.

import { type ApnsDeps, apnsConfigured, type PushEnv, sendToApns } from "./apns";
import { type Env, error, json } from "./env";

export type { Env };

export const MAX_BODY_BYTES = 4096;
export const SENDS_PER_MINUTE = 30;
const WINDOW_MS = 60_000;

const TOKEN_RE = /^[0-9a-fA-F]{64,200}$/;
const PUSH_ID_RE = /^[A-Za-z0-9_-]{22}$/;
const SESSION_ID_RE = /^[A-Za-z0-9_:-]{1,128}$/;
const APPROVAL_ID_RE = /^[A-Za-z0-9_.:@-]{1,128}$/;
const KINDS = new Set(["needs_input", "finished", "failed"]);

interface DeviceRow {
  push_id: string;
  token: string;
  env: PushEnv;
  secret_hash: string;
}

function randomBase64url(bytes: number): string {
  const buf = new Uint8Array(bytes);
  crypto.getRandomValues(buf);
  let binary = "";
  for (const b of buf) binary += String.fromCharCode(b);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

async function sha256Hex(text: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function sameHex(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

function codePoints(s: string): number {
  let n = 0;
  for (const _ of s) n++;
  return n;
}

function hasControl(s: string): boolean {
  return /[\u0000-\u001f\u007f]/.test(s);
}

type Body = { ok: true; value: Record<string, unknown> } | { ok: false; response: Response };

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

async function readJson(request: Request): Promise<Body> {
  const type = request.headers.get("content-type") ?? "";
  if (!type.toLowerCase().startsWith("application/json")) {
    return { ok: false, response: error(400, "json_only") };
  }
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

function bearer(request: Request): string {
  const header = request.headers.get("authorization") ?? "";
  const match = /^Bearer\s+(\S+)$/i.exec(header);
  return match ? match[1] : "";
}

const NOT_FOUND = () => error(404, "not_found");

// Unknown device and wrong secret answer the same, after the same hashing work.
async function authorize(env: Env, pushId: string, secret: string): Promise<DeviceRow | null> {
  const presented = await sha256Hex(secret);
  const row = PUSH_ID_RE.test(pushId)
    ? await env.DB.prepare("SELECT push_id, token, env, secret_hash FROM devices WHERE push_id = ?")
        .bind(pushId)
        .first<DeviceRow>()
    : null;
  const expected = row?.secret_hash ?? "0".repeat(64);
  const match = sameHex(presented, expected);
  return row && secret && match ? row : null;
}

async function register(request: Request, env: Env, now: number): Promise<Response> {
  const body = await readJson(request);
  if (!body.ok) return body.response;
  const { token, env: pushEnv } = body.value;
  if (typeof token !== "string" || !TOKEN_RE.test(token)) return error(400, "bad_token");
  if (pushEnv !== "sandbox" && pushEnv !== "production") return error(400, "bad_env");
  const normalized = token.toLowerCase();
  const pushId = randomBase64url(16);
  const secret = randomBase64url(32);
  const secretHash = await sha256Hex(secret);
  await env.DB.batch([
    env.DB.prepare("DELETE FROM devices WHERE token = ?").bind(normalized),
    env.DB.prepare(
      "INSERT INTO devices (push_id, token, env, secret_hash, created_at) VALUES (?, ?, ?, ?, ?)",
    ).bind(pushId, normalized, pushEnv, secretHash, now),
  ]);
  return json({ push_id: pushId, secret });
}

function validText(v: unknown, max: number): v is string {
  return typeof v === "string" && codePoints(v) <= max && !hasControl(v);
}

async function send(request: Request, env: Env, deps: ApnsDeps): Promise<Response> {
  const body = await readJson(request);
  if (!body.ok) return body.response;
  const v = body.value;
  const pushId = typeof v.push_id === "string" ? v.push_id : "";
  const device = await authorize(env, pushId, bearer(request));
  if (!device) return NOT_FOUND();

  if (typeof v.session_id !== "string" || !SESSION_ID_RE.test(v.session_id)) return error(400, "bad_session_id");
  if (!validText(v.title, 120)) return error(400, "bad_title");
  if (!validText(v.body, 240)) return error(400, "bad_body");
  if (typeof v.kind !== "string" || !KINDS.has(v.kind)) return error(400, "bad_kind");
  if (v.approval_id !== undefined && (typeof v.approval_id !== "string" || !APPROVAL_ID_RE.test(v.approval_id))) {
    return error(400, "bad_approval_id");
  }
  if (!apnsConfigured(env)) return error(503, "not_configured");

  const now = deps.now();
  const counted = await env.DB.prepare(
    `UPDATE devices SET
       window_count = CASE WHEN ?1 - window_start >= ?2 THEN 1 ELSE window_count + 1 END,
       window_start = CASE WHEN ?1 - window_start >= ?2 THEN ?1 ELSE window_start END
     WHERE push_id = ?3
     RETURNING window_count`,
  )
    .bind(now, WINDOW_MS, device.push_id)
    .first<{ window_count: number }>();
  if (!counted) return NOT_FOUND();
  if (counted.window_count > SENDS_PER_MINUTE) return error(429, "rate_limited");

  const outcome = await sendToApns(env, deps, device, {
    sessionId: v.session_id,
    title: v.title,
    body: v.body,
    approvalId: typeof v.approval_id === "string" ? v.approval_id : undefined,
  });
  if (outcome.kind === "gone") {
    await env.DB.prepare("DELETE FROM devices WHERE push_id = ?").bind(device.push_id).run();
    return json({ gone: true }, 410);
  }
  if (outcome.kind === "failed") return error(502, "apns", outcome.reason);
  await env.DB.prepare("UPDATE devices SET last_sent_at = ? WHERE push_id = ?").bind(now, device.push_id).run();
  return json({ ok: true });
}

async function unregister(request: Request, env: Env, pushId: string): Promise<Response> {
  const device = await authorize(env, pushId, bearer(request));
  if (!device) return NOT_FOUND();
  await env.DB.prepare("DELETE FROM devices WHERE push_id = ?").bind(device.push_id).run();
  return new Response(null, { status: 204 });
}

export function createHandler(deps: ApnsDeps) {
  return async (request: Request, env: Env): Promise<Response> => {
    const url = new URL(request.url);
    const path = url.pathname;
    if (path === "/v1/devices") {
      return request.method === "POST" ? register(request, env, deps.now()) : error(405, "method_not_allowed");
    }
    if (path === "/v1/send") {
      return request.method === "POST" ? send(request, env, deps) : error(405, "method_not_allowed");
    }
    if (path.startsWith("/v1/devices/")) {
      const pushId = path.slice("/v1/devices/".length);
      return request.method === "DELETE" ? unregister(request, env, pushId) : error(405, "method_not_allowed");
    }
    if (path === "/healthz") return json({ ok: true });
    return NOT_FOUND();
  };
}

const handle = createHandler({ fetch: (input, init) => fetch(input, init), now: Date.now });

export default {
  fetch: (request: Request, env: Env) => handle(request, env),
} satisfies ExportedHandler<Env>;
