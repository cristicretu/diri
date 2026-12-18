export interface Env {
  DB: D1Database;
  /** Bundle id the phone app ships under. */
  APNS_TOPIC?: string;
  /** Secrets. Unset means sends answer 503 until the owner adds them. */
  APNS_KEY_P8?: string;
  APNS_KEY_ID?: string;
  APNS_TEAM_ID?: string;
  /** Tests only: replaces api.push.apple.com / api.sandbox.push.apple.com. */
  APNS_ORIGIN?: string;
}

export function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json" },
  });
}

export function error(status: number, code: string, detail?: string): Response {
  return json(detail ? { error: code, detail } : { error: code }, status);
}
