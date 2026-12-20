# Diri push signer Worker

Stateless Cloudflare Worker at `https://push.diri.sh` that signs and forwards
"a session needs you" notifications from a user's Mac to Apple Push Notification
service (APNs).

There is **no database, no KV, no R2, and no npm dependencies**. Each Mac owns
its own paired device list (`phone-push.json`, protected by the Mac's existing
pairing auth); this Worker only holds the iOS app's `.p8` APNs signing key and
runs within Cloudflare's free tier.

```
iPhone ──POST /api/push {id, token, sandbox}──▶ Mac (phone-push.json, 0600)
Mac    ──POST /v1/send {token, ...}───────────▶ Worker ──HTTP/2 + ES256 JWT──▶ APNs ──▶ iPhone
```

Nothing is stored or logged by the Worker.

## Endpoint

All requests are JSON, at most 2 KiB.

### `POST /v1/send`

```json
{
  "token": "<64-hex APNs device token>",
  "sandbox": false,
  "session_id": "dt46b406a1725f4860",
  "title": "Claude Code · storefront",
  "body": "Needs your input",
  "approval_id": "codex-1@1700000000001"
}
```

| Check | Response |
| --- | --- |
| `token` not 64 hex chars, `sandbox` not boolean, `session_id` not 1–128 of `[A-Za-z0-9_:-]`, `title` empty / over 120 chars / control chars, `body` empty / over 240 chars / control chars, `approval_id` not 1–128 of `[A-Za-z0-9_.:@-]` | 400 |
| body over 2 KiB (checked while streaming) | 413 |
| per-IP (60/min) or per-token-hash (30/min) Cloudflare rate limit | 429 |
| APNs secrets or rate limiter bindings not configured | 503 |
| APNs says the token is gone (`410`, or `400` `BadDeviceToken` / `DeviceTokenNotForTopic` / `Unregistered`); the Mac prunes it from `phone-push.json` | 410 `{"gone": true}` |
| any other APNs error | 502 `{"error": "apns", "detail": "<APNs reason>"}` |
| sent | 200 `{"ok": true}` |

The APNs request sets `apns-topic` = `APNS_TOPIC` (`dev.dirijor.ios`),
`apns-push-type: alert`, `apns-priority: 10`, and `apns-collapse-id` = the first
32 hex characters of SHA-256 over `<session_id>\n<approval_id ?? "summary">`.
The payload uses `"interruption-level": "active"` and sets `category` to
`DIRI_APPROVAL` when `approval_id` is present (`DIRI_SESSION` otherwise).

The provider token is an ES256 JWT signed with WebCrypto from `APNS_KEY_P8` and
cached for 50 minutes (Apple requires refresh no more than every 20 minutes and
at least every 60).

### `GET /healthz`

Returns `200 {"ok": true}`.

## Deploy (once)

No database or migrations are needed. From this folder:

```sh
cd push
npx --yes wrangler@4.124.0 login

# APNs key: Apple Developer → Certificates, IDs & Profiles → Keys → new key with
# Apple Push Notifications service. Download the .p8 once.
npx --yes wrangler@4.124.0 secret put APNS_KEY_P8 < AuthKey_XXXXXXXXXX.p8
printf '%s' XXXXXXXXXX | npx --yes wrangler@4.124.0 secret put APNS_KEY_ID
printf '%s' A56RVNJ69X | npx --yes wrangler@4.124.0 secret put APNS_TEAM_ID

npx --yes wrangler@4.124.0 deploy
```

The App ID (`dev.dirijor.ios`) also needs the Push Notifications capability in
the Apple Developer portal before TestFlight/App Store builds can obtain an APNs
device token.

**Hostname.** `wrangler deploy` prints `https://diri-push.<account>.workers.dev`.
For `https://push.diri.sh`, uncomment `routes` in `wrangler.jsonc` and deploy
again. To point the Mac app at your own Worker, set `DIRI_PUSH_URL`.

## Tests

```sh
node --test test/*.test.ts                                      # Node 24, no install
npx --yes wrangler@4.124.0 deploy --dry-run --outdir .wrangler/dry-run
```
