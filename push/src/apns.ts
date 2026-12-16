// Apple Push Notification service: provider token (ES256 JWT) and one send.
// APNs speaks HTTP/2 only. A deployed Worker's fetch reaches it over HTTP/2
// through Cloudflare's proxy; local workerd cannot, so tests fake APNs.

import type { Env } from "./env";

export type PushEnv = "sandbox" | "production";

const HOSTS: Record<PushEnv, string> = {
  production: "https://api.push.apple.com",
  sandbox: "https://api.sandbox.push.apple.com",
};

/** APNs wants a token no older than an hour and refreshed no more than every 20 minutes. */
export const JWT_LIFETIME_MS = 40 * 60 * 1000;

interface CachedJwt {
  key: string;
  token: string;
  issuedAt: number;
}

let cached: CachedJwt | null = null;

export function resetJwtCache(): void {
  cached = null;
}

function base64url(bytes: Uint8Array): string {
  let binary = "";
  for (const b of bytes) binary += String.fromCharCode(b);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function base64urlText(text: string): string {
  return base64url(new TextEncoder().encode(text));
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

async function signJwt(pem: string, keyId: string, teamId: string, now: number): Promise<string> {
  const key = await crypto.subtle.importKey(
    "pkcs8",
    pemToDer(pem),
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
  const header = base64urlText(JSON.stringify({ alg: "ES256", kid: keyId }));
  const claims = base64urlText(JSON.stringify({ iss: teamId, iat: Math.floor(now / 1000) }));
  const input = `${header}.${claims}`;
  // WebCrypto returns r||s, which is already the JOSE signature format.
  const signature = await crypto.subtle.sign(
    { name: "ECDSA", hash: "SHA-256" },
    key,
    new TextEncoder().encode(input),
  );
  return `${input}.${base64url(new Uint8Array(signature))}`;
}

export async function providerToken(env: Env, now: number): Promise<string> {
  const pem = env.APNS_KEY_P8 ?? "";
  const keyId = env.APNS_KEY_ID ?? "";
  const teamId = env.APNS_TEAM_ID ?? "";
  const cacheKey = `${keyId}:${teamId}`;
  if (cached && cached.key === cacheKey && now - cached.issuedAt < JWT_LIFETIME_MS) return cached.token;
  const token = await signJwt(pem, keyId, teamId, now);
  cached = { key: cacheKey, token, issuedAt: now };
  return token;
}

export function apnsConfigured(env: Env): boolean {
  return Boolean(env.APNS_KEY_P8 && env.APNS_KEY_ID && env.APNS_TEAM_ID);
}

export interface Notification {
  sessionId: string;
  title: string;
  body: string;
  approvalId?: string;
}

export function apnsPayload(n: Notification): Record<string, unknown> {
  const payload: Record<string, unknown> = {
    aps: {
      alert: { title: n.title, body: n.body },
      sound: "default",
      "thread-id": n.sessionId,
      category: n.approvalId ? "DIRI_APPROVAL" : "DIRI_SESSION",
      "interruption-level": "time-sensitive",
    },
    session_id: n.sessionId,
  };
  if (n.approvalId) payload.approval_id = n.approvalId;
  return payload;
}

export type SendOutcome =
  | { kind: "sent" }
  | { kind: "gone" }
  | { kind: "failed"; status: number; reason: string };

export interface ApnsDeps {
  fetch: typeof fetch;
  now: () => number;
}

export async function sendToApns(
  env: Env,
  deps: ApnsDeps,
  device: { token: string; env: PushEnv },
  n: Notification,
): Promise<SendOutcome> {
  const origin = env.APNS_ORIGIN ?? HOSTS[device.env];
  const jwt = await providerToken(env, deps.now());
  let response: Response;
  try {
    response = await deps.fetch(`${origin}/3/device/${device.token}`, {
      method: "POST",
      headers: {
        authorization: `bearer ${jwt}`,
        "apns-topic": env.APNS_TOPIC || "dev.dirijor.ios",
        "apns-push-type": "alert",
        "apns-priority": "10",
        "apns-collapse-id": await collapseId(n.sessionId, n.approvalId),
        "content-type": "application/json",
      },
      body: JSON.stringify(apnsPayload(n)),
    });
  } catch {
    return { kind: "failed", status: 0, reason: "unreachable" };
  }
  if (response.status === 200) {
    await response.body?.cancel();
    return { kind: "sent" };
  }
  let reason = "";
  try {
    const parsed = (await response.json()) as { reason?: unknown };
    if (typeof parsed.reason === "string") reason = parsed.reason.slice(0, 64);
  } catch {
    reason = "";
  }
  if (response.status === 410) return { kind: "gone" };
  if (response.status === 400 && (reason === "BadDeviceToken" || reason === "DeviceTokenNotForTopic")) {
    return { kind: "gone" };
  }
  return { kind: "failed", status: response.status, reason: reason || `status_${response.status}` };
}

// An actionable push and a later summary for the same session must not replace each other.
// Hashing keeps the two distinct at any id length (the header allows 64 bytes).
export async function collapseId(sessionId: string, approvalId?: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`${sessionId}\n${approvalId ?? "summary"}`));
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("").slice(0, 32);
}
