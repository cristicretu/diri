# Diri push relay Worker

Sends the iPhone app a notification when a session on the Mac needs you. The phone registers its APNs device token here once and gets back a `push_id` and a secret, which it hands to the Mac over the pairing. The Mac then posts "this session needs you" with that secret, and the Worker forwards it to Apple.

The APNs key never leaves the Worker, and the Mac can only reach phones that registered themselves.

```
iPhone ──POST /v1/devices {token, env}──▶ Worker ──▶ D1 (token, sha256(secret))
       ◀── {push_id, secret} ──
iPhone ──push_id + secret (pairing)──▶ Mac
Mac ──POST /v1/send (Bearer secret)──▶ Worker ──HTTP/2 + ES256 JWT──▶ APNs ──▶ iPhone
```

It is a Cloudflare Worker with one D1 binding (`DB`, table `devices`; schema in `migrations/`). It stores the device token, the APNs environment and the SHA-256 of the secret. It does not store or log titles, bodies, tokens or secrets.

## Endpoints

All requests are JSON, at most 4 KiB.

### `POST /v1/devices`

`{"token": "<hex APNs device token>", "env": "sandbox" | "production"}` → 200 `{"push_id", "secret"}`.

`push_id` is 22 base64url characters, `secret` 32 random bytes in base64url. Registering a token again replaces its earlier row, so the old secret stops working. Use `sandbox` for debug builds and `production` for TestFlight and App Store builds; sending a debug token to the production host gets it deleted.

### `POST /v1/send`

Header `Authorization: Bearer <secret>`.

```json
{"push_id": "…", "session_id": "dt46b406a1725f4860", "title": "Fix the reader",
 "body": "Wants to run a command", "kind": "needs_input", "approval_id": "optional"}
```

| Check | Response |
|---|---|
| unknown `push_id` or wrong secret (the same answer for both) | 404 |
| `session_id` not 1–128 of `[A-Za-z0-9_-]`, `title` over 120 or `body` over 240 characters or containing control characters, `kind` not `needs_input`/`finished`/`failed`, `approval_id` not 1–128 of `[A-Za-z0-9_.:-]` | 400 |
| more than 30 sends in a minute for this device | 429 |
| APNs secrets not set | 503 |
| APNs says the token is gone (410, or 400 `BadDeviceToken` / `DeviceTokenNotForTopic`); the row is deleted | 410 `{"gone": true}` |
| any other APNs error | 502 `{"error": "apns", "detail": "<APNs reason>"}` |
| sent | 200 `{"ok": true}` |

The APNs request has `apns-topic` = `APNS_TOPIC` (`dev.dirijor.ios`), `apns-push-type: alert`, `apns-priority: 10` and `apns-collapse-id` = the first 32 hex characters of SHA-256 over the session id and the approval id (or `summary`), so a newer alert for the same request replaces the older one, and a summary never replaces a push that has Allow/Deny buttons. The payload:

```json
{"aps": {"alert": {"title": "…", "body": "…"}, "sound": "default",
         "thread-id": "<session_id>", "category": "DIRI_APPROVAL",
         "interruption-level": "time-sensitive"},
 "session_id": "<session_id>", "approval_id": "<approval_id>"}
```

`category` is `DIRI_APPROVAL` when there is an `approval_id` (the app shows Allow and Deny on the notification) and `DIRI_SESSION` otherwise. Without one, `approval_id` is left out.

The provider token is an ES256 JWT signed with WebCrypto from `APNS_KEY_P8`, reused for 40 minutes (Apple wants it refreshed at most every 20 minutes and at least every 60).

### `DELETE /v1/devices/<push_id>`

Header `Authorization: Bearer <secret>` → 204, or 404 as above. The phone calls this when notifications are turned off.

## Deploy

APNs answers only over HTTP/2. A deployed Worker reaches it over HTTP/2 through Cloudflare's network, but local `wrangler dev` cannot (workerd has no HTTP/2 client), so real notifications only go out from a deployed Worker. The tests fake APNs.

One-time setup, from this folder, by the owner of the Apple developer team that ships the app:

```sh
pnpm install
pnpm exec wrangler login

# 1. Storage.
pnpm exec wrangler d1 create diri-push            # paste database_id into wrangler.jsonc
pnpm exec wrangler d1 migrations apply diri-push --remote

# 2. APNs key: Apple Developer → Certificates, IDs & Profiles → Keys → new key with
#    Apple Push Notifications service. Download the .p8 once.
pnpm exec wrangler secret put APNS_KEY_P8 < AuthKey_XXXXXXXXXX.p8
printf '%s' XXXXXXXXXX | pnpm exec wrangler secret put APNS_KEY_ID     # the key's id
printf '%s' A56RVNJ69X | pnpm exec wrangler secret put APNS_TEAM_ID    # the team id

# 3. Check, then ship.
pnpm run check        # tsc, tests, wrangler deploy --dry-run
pnpm exec wrangler deploy
```

The app id (`dev.dirijor.ios`) also needs the Push Notifications capability in the developer portal before the app can get a device token.

**Hostname.** `wrangler deploy` prints `https://diri-push.<account>.workers.dev`, which works immediately. For `https://push.diri.sh`, the `diri.sh` zone must be on the same account; uncomment the `routes` entry in `wrangler.jsonc` and deploy again.

## Develop

```sh
pnpm test        # vitest in the Workers runtime, APNs faked
pnpm typecheck
```

`APNS_ORIGIN` replaces the APNs host and exists for tests only; leave it unset in production.
