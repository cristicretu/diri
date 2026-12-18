-- One row per phone that asked for notifications. The secret is kept only as
-- its SHA-256; the Mac holds the secret itself.
CREATE TABLE devices (
  push_id      TEXT PRIMARY KEY,
  token        TEXT NOT NULL,
  env          TEXT NOT NULL CHECK (env IN ('sandbox', 'production')),
  secret_hash  TEXT NOT NULL,
  created_at   INTEGER NOT NULL,
  last_sent_at INTEGER,
  -- Sends in the current one-minute window, for the per-device rate limit.
  window_start INTEGER NOT NULL DEFAULT 0,
  window_count INTEGER NOT NULL DEFAULT 0
);

CREATE INDEX devices_token ON devices (token);
