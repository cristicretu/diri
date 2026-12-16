import type { D1Migration } from "@cloudflare/vitest-pool-workers";

declare global {
  namespace Cloudflare {
    // Mirrors src/env.ts; the test pool injects TEST_MIGRATIONS.
    interface Env {
      DB: D1Database;
      APNS_TOPIC?: string;
      APNS_KEY_P8?: string;
      APNS_KEY_ID?: string;
      APNS_TEAM_ID?: string;
      APNS_ORIGIN?: string;
      TEST_MIGRATIONS: D1Migration[];
    }
  }
}

export {};
