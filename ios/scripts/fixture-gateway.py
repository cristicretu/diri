#!/usr/bin/env python3
"""A made-up Mac for the iPhone app: synthetic projects, chats and a diff.

    scripts/fixture-gateway.py [--port 7391] [--today]

Serves the gateway's HTTP API from memory, on this machine only, with nothing
real behind it. `--today` serves only the routes a Diri 1.0 Mac has, so the
app's fallbacks can be looked at too. Point a simulator at it with

    xcrun simctl launch <device> dev.dirijor.ios \\
        -endpoint 'http://127.0.0.1:7391/?token=fixture'

`POST /fixture/reset` puts everything back; `POST /fixture/down {"seconds": n}`
makes every request hang up for a while, like a train tunnel. To misbehave on
purpose, for the app's reliability tests:

    /fixture/fail  {"path": "/api/sessions", "times": 2, "status": 503}
                   the next requests to a path fail; status 0 hangs up
    /fixture/slow  {"path": "/api/project/icon", "seconds": 3, "times": 1}
                   the next requests to a path answer late
    /fixture/drop-streams     every open event stream ends, as in a restart
    /fixture/tall-ask {"id": "s_palette", "of": "many"}
                   the agent asks with more text than a phone can show: "many"
                   options on two questions, or "one" that is very long
    /fixture/quiet {"id": "s_receipts", "title": "…"}
                   a session changes and no event says so (a lost event)
    /fixture/many  {"count": 400}   that many more sessions
    /fixture/ask   {"id": "s_palette", "ask": {...}}   the agent asks again; no
                   "ask" asks three questions, "ask": null withdraws it
    GET /fixture/answers      what the app sent to /answer, oldest first
    /fixture/code             a chat whose code blocks have long lines
    /fixture/signed-out       a chat that stopped because Claude is signed out
    /fixture/lacks {"features": ["skills"]}   an older Mac, without these
    /fixture/side-model {"sid": "s_search", "model": "gpt-6.3-astra"}   only the raw ID is known
    /fixture/empty-models {"on": true}   the Mac hasn't found its models yet
    /fixture/models-of {"provider": "claude"}   it has only asked that agent so far; no "provider" lists them all
    /fixture/patch {"path": "README.md", "patch": "@@ …"}
                   a changed file changes again; no "patch" puts it back
    /fixture/agent-terminal   an agent in a terminal, "s_term", with changes
    GET /fixture/sent         what the app sent to /send, oldest first
    /fixture/tables {"stream": false}  a chat whose tables hold lists and
                   line breaks as inline HTML; streamed if asked
    /fixture/stream {"sid": "s_long", "text": "…"}
                   a reply arrives a few words at a time
    GET /fixture/uploads      the names files were uploaded under
    /fixture/schedules, /fixture/lose, /fixture/clone     see fixture_tasks.py
    GET /fixture/log          how many requests each path answered with 200

`--also-port N` serves a second Mac ("Laptop") on port N, with sessions of its
own and one project named the same as the first Mac's.
"""

import argparse
import copy
import json
import queue
import struct
import threading
import time
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlsplit

import fixture_spaces
import fixture_tasks

TOKEN = "fixture"
MINUTE = 60_000


def now():
    return int(time.time() * 1000)


REPLY = """The duplicate receipts came from the retry, not the webhook. When the mail provider took longer than 10 seconds we gave up and sent again, but the first message had already gone out.

I changed three things:

- **One key per receipt.** `sendReceipt` now passes the order id as the idempotency key, so a second attempt is the same message to the provider.
- **Retry only on refusal.** A timeout is no longer treated as a failure. It is checked 30 seconds later instead.
- **A test that times out.** It holds the first response for 12 seconds and expects exactly one receipt.

```ts
await mail.send(receipt, {
  idempotencyKey: `receipt-${order.id}`,
  timeout: 10_000,
})
```

### What I left alone

The 212 customers who already got two copies. Their orders are fine, and a correction email would be a third message. If you want one anyway, `scripts/receipts.ts --list-duplicates` prints the addresses.

All 48 tests in `packages/billing` pass."""

NOTE = """# Reading view

Photos glare at night. Dim only the bright ones.

## To do
- [x] Follow the system setting
- [ ] Measure brightness on upload
- [ ] Try it on an old phone

> Text first, photos second.
"""

PATCH = {
    "src/receipts/send.ts": """@@ -14,22 +14,27 @@ export async function sendReceipt(order: Order) {
   const receipt = renderReceipt(order)
-  for (let attempt = 0; attempt < 3; attempt++) {
-    try {
-      return await mail.send(receipt, { timeout: 10_000 })
-    } catch (error) {
-      log.warn("receipt failed, retrying", { attempt })
-    }
-  }
-  throw new ReceiptError(order.id)
+  try {
+    return await mail.send(receipt, {
+      idempotencyKey: `receipt-${order.id}`,
+      timeout: 10_000,
+    })
+  } catch (error) {
+    if (error instanceof TimeoutError) {
+      // It may have gone out. Ask before sending again.
+      return checkLater(order.id, { delay: 30_000 })
+    }
+    throw new ReceiptError(order.id, { cause: error })
+  }
 }
""",
    "src/receipts/check.ts": """@@ -0,0 +1,12 @@
+import { mail } from "../mail"
+import { schedule } from "../jobs"
+
+/** Looks up a receipt by its key and sends it only if the provider never got it. */
+export async function checkLater(orderId: string, { delay }: { delay: number }) {
+  return schedule(delay, async () => {
+    const sent = await mail.find(`receipt-${orderId}`)
+    if (!sent) await sendReceipt(await orders.get(orderId))
+  })
+}
""",
    "src/receipts/send.test.ts": """@@ -41,6 +41,18 @@ describe("sendReceipt", () => {
     expect(outbox).toHaveLength(1)
   })
+
+  it("sends one receipt when the provider is slow", async () => {
+    provider.holdFirstResponse(12_000)
+    await sendReceipt(order)
+    await clock.advance(60_000)
+    expect(outbox).toHaveLength(1)
+  })
 })
""",
    "README.md": """@@ -88,3 +88,5 @@ Receipts
-Receipts are retried three times.
+Receipts carry the order id as their key. A timeout is checked
+after 30 seconds and sent again only if it never arrived.
""",
}


def step(label, kind="other", **extra):
    return {"label": label, "kind": kind, **extra}


LONG_TOPICS = ["the cache", "the importer", "search ranking", "the sync worker", "the billing export", "image uploads",
               "the settings page", "rate limits", "the migration", "push notifications", "the sidebar", "error reporting"]


def long_chat(turns=180):
    """A long synthetic chat: prose, lists, inline code, code blocks, tables,
    quotes and steps, so scrolling it is a fair test."""
    t = now() - turns * 4 * MINUTE
    log = []
    for i in range(turns):
        topic = LONG_TOPICS[i % len(LONG_TOPICS)]
        log.append({"id": f"m_{2 * i + 1}", "role": "user", "startedAt": t + i * 4 * MINUTE, "state": "done",
                    "text": f"Turn {i + 1}: look at {topic} again." + (" It still feels slow when the list is long, and the "
                    "numbers on the dashboard do not match what people see." if i % 3 == 0 else "")})
        parts = [f"I looked at {topic}. The slow part is `load_{i % 7}()`, which reads every row before it filters, "
                 f"so a list of {100 + i * 13} rows costs about {4 + i % 9} ms on this Mac. Reading only what is on screen fixes it."]
        if i % 2 == 0:
            parts.append("What changed:\n\n- **Fewer reads.** The query now stops at the first page.\n"
                         f"- **One cache key per page.** `page-{i}` replaces the old global key.\n"
                         "- **A test** that fills the list with 5,000 rows and checks the first page arrives in under 20 ms.")
        if i % 3 == 0:
            parts.append("```swift\nfunc firstPage(of rows: [Row], size: Int = 40) -> ArraySlice<Row> {\n"
                         f"    // Turn {i + 1}: stop at what fits.\n    let end = min(rows.count, size)\n"
                         "    return rows[0 ..< end]\n}\n```")
        if i % 5 == 0:
            parts.append("| Case | Before | After |\n| --- | --- | --- |\n"
                         f"| 100 rows | {12 + i % 5} ms | 3 ms |\n| 1,000 rows | {90 + i % 11} ms | 4 ms |\n| 5,000 rows | 410 ms | 6 ms |")
        if i % 7 == 0:
            parts.append("> The first page has to be quick. The rest can arrive while the person reads.")
        if i % 4 == 1:
            parts.append(f"### What is left\n\nThe export still reads everything. That is fine for now: it runs at night, and "
                         f"takes {2 + i % 6} minutes.")
        kinds = ["read", "search", "edit", "command", "other"]
        steps = [step(f"{['Read', 'Search', 'Edited', 'Run', 'Checked'][k % 5]} src/{topic.replace(' ', '_')}/{k}.rs", kinds[k % 5])
                 for k in range(3 + i % 10)]
        log.append({"id": f"m_{2 * i + 2}", "role": "agent", "model": "Opus 5.5", "text": "\n\n".join(parts),
                    "startedAt": t + i * 4 * MINUTE, "workedSeconds": 60 + i % 300, "state": "done", "steps": steps})
    return log


def build_state(settled=0, laptop=False):
    if laptop:
        return laptop_state()
    t = now()
    projects = [
        {"id": "p_store", "name": "storefront", "root": "/Users/sam/code/storefront", "icon": "%x" % time.time_ns()},  # new each reset: no cached picture,
        {"id": "p_tide", "name": "tidepool", "root": "/Users/sam/code/tidepool",
         "style": {"icon": "anchor", "color": "teal"}},
        {"id": "p_site", "name": "field-notes", "root": "/Users/sam/code/field-notes"},
    ]

    def session(sid, project, title, kind="claudeCode", status=None, age=0, seen=True, **extra):
        root = next(p["root"] for p in projects if p["id"] == project)
        updated = t - age * MINUTE
        return {
            "id": sid, "kind": kind if isinstance(kind, dict) else {kind: {}}, "cwd": root, "projectID": project,
            "title": title, "status": status or {"idle": {}}, "createdAt": t - 400 * MINUTE + len(sid) * 1000,
            "updatedAt": updated, "lastSeenAt": t if seen else updated - 1000, "pinned": False, **extra,
        }

    waiting_permission = {"needsInput": {"_0": "permission"}}
    waiting_question = {"needsInput": {"_0": "question"}}
    sessions = [
        session("s_migrate", "p_store", "Add address book to checkout", status=waiting_permission, age=2, seen=False,
                gitBranch="address-book",
                needsInput={"kind": "permission", "summary": "Claude needs your permission to use Bash",
                            "promptExcerpt": "pnpm db:migrate --env staging", "options": ["Yes", "Yes, always", "No"],
                            "riskHint": "neutral", "occurredAt": t - 2 * MINUTE},
                surface="chat", model={"id": "claude-opus-5-5", "label": "Claude Opus 5.5"}, permMode="ask",
                approval={"id": "ap_1", "title": "Run a command", "detail": "pnpm db:migrate --env staging",
                          "reason": "Adds the addresses table so I can test the form against real rows.",
                          "ruleLabel": "Always allow pnpm db:migrate …",
                          "previewPath": "prisma/migrations/20260418_addresses/migration.sql",
                          "preview": "@@ -0,0 +1,6 @@\n+CREATE TABLE \"Address\" (\n+  \"id\" TEXT PRIMARY KEY,\n+  \"customerId\" TEXT NOT NULL,\n+  \"line1\" TEXT NOT NULL,\n+  \"isDefault\" BOOLEAN DEFAULT false\n+);",
                          "createdAt": t - 2 * MINUTE}, approvalCount=1,
                changes={"files": 6, "added": 214, "removed": 9}),
        session("s_palette", "p_site", "Dark mode for the reading view", kind="codex", status=waiting_question, age=9,
                seen=False, gitBranch="dark-reading",
                needsInput={"kind": "question", "summary": "Which photos should dim in dark mode?",
                            "promptExcerpt": "Which photos should dim in dark mode?",
                            "options": ["All of them", "Only bright ones", "None"], "occurredAt": t - 9 * MINUTE},
                surface="chat", model={"id": "gpt-5.6", "label": "GPT-5.6"},
                ask={"id": "ask_1", "questions": [{"header": "Photos", "question": "Which photos should dim in dark mode?",
                     "multiSelect": False, "options": [
                         {"label": "All of them", "description": "Same 85% brightness everywhere"},
                         {"label": "Only bright ones", "description": "Measure each photo when it is uploaded"},
                         {"label": "None", "description": "Leave photos as they are"}]}]}),
        session("s_receipts", "p_store", "Customers get two receipts", age=4, seen=False, gitBranch="one-receipt",
                surface="chat", model={"id": "claude-opus-5-5", "label": "Claude Opus 5.5"}, permMode="auto",
                preview="The duplicate receipts came from the retry, not the webhook.",
                changes={"files": 4, "added": 37, "removed": 10}),
        session("s_search", "p_tide", "Make search work offline", status={"working": {}}, age=0,
                gitBranch="offline-search", surface="chat", model={"id": "claude-opus-5-5", "label": "Claude Opus 5.5"},
                activity="Running cargo test -p index", turnStartedAt=t - 6 * MINUTE, steerOk=True,
                changes={"files": 11, "added": 482, "removed": 77}),
        session("s_media", "p_store", "Checkout demo video & report", age=3, seen=False, gitBranch="checkout-demo",
                surface="chat", model={"id": "claude-opus-5-5", "label": "Claude Opus 5.5"}, permMode="auto",
                preview="I recorded the animation and exported the breakdown.",
                changes={"files": 4, "added": 37, "removed": 10}),
        # A session listed before the Mac learned the model's display name.
        session("s_tide_ci", "p_tide", "Linux build fails on arm64", kind="codex", status={"working": {}}, age=1,
                gitBranch="arm64-ci", surface="chat", permMode="full", model={"id": "gpt-6.3-astra", "label": "gpt-6.3-astra"},
                activity="Reading .github/workflows/release.yml", turnStartedAt=t - 1 * MINUTE),
        session("s_rss", "p_site", "RSS feed drops images", kind="gemini", age=95, surface="chat",
                model={"id": "gemini-4-neon-high", "label": "Gemini Neon", "effort": "high"},
                preview="Images now use absolute URLs, so readers load them.", changes={"files": 2, "added": 19, "removed": 6}),
        session("s_shell", "p_store", "pnpm dev", kind="shell", age=180, surface="terminal", parentID="s_receipts"),
        session("s_logs", "p_tide", "tail -f server.log", kind="shell", age=200, surface="terminal"),
        # Unopened 1.0 sessions the Mac will not open: one that still runs elsewhere, one on a host it has no files for.
        session("d1_busy", "p_tide", "Trim the changelog", age=320, surface="chat",
                model={"id": "claude-opus-5-5", "label": "Claude Opus 5.5"}, refuses=(409, BUSY)),
        session("r:d1_shell", "p_tide", "Nightly backup", kind="shell", age=330, surface="terminal", refuses=(502, NO_FILES)),
        session("s_note", "p_site", "Reading view", kind={"agent": {"id": "note"}}, age=2900, surface="note", noteId="n_1"),
        session("s_tax", "p_store", "Round tax per line, not per order", age=300, gitBranch="tax-rounding", surface="chat",
                model={"id": "claude-opus-5-5", "label": "Claude Opus 5.5"},
                preview="Totals now match the invoices to the cent."),
        session("s_old", "p_tide", "Rename the config file", age=1500, surface="chat", settled=True,
                model={"id": "claude-sonnet-5-5", "label": "Claude Sonnet 5.5"}, preview="Renamed, with a note in the changelog."),
    ]
    sessions += [session(f"d1_{i:04}", projects[i % 3]["id"], f"Old session {i + 1}", age=3000 + 60 * i, surface="chat",
                         settled=True) for i in range(settled)]
    messages = {
        "s_receipts": [
            {"id": "m_1", "role": "user", "text": "Some customers get the same receipt twice. Find out why and fix it.",
             "startedAt": t - 22 * MINUTE, "state": "done"},
            {"id": "m_2", "role": "agent", "model": "Opus 5.5", "text": REPLY, "startedAt": t - 22 * MINUTE,
             "workedSeconds": 754, "state": "done", "steps": [
                 step("Search sendReceipt", "search", detail={"tool": "Grep", "pattern": "sendReceipt", "output": "src/receipts/send.ts:14:export async function sendReceipt(order: Order) {\nsrc/receipts/send.test.ts:41:describe(\"sendReceipt\", () => {"}),
                 step("Read src/receipts/send.ts", "read", detail={"tool": "Read", "filePath": "src/receipts/send.ts"}),
                 step("Read src/mail/provider.ts", "read"),
                 step("Run pnpm test billing", "command", failed=True, detail={"tool": "Bash", "command": "pnpm test billing", "exitCode": 1, "output": "FAIL src/receipts/send.test.ts\n  × sends one receipt when the provider is slow (12004 ms)\n    Expected length: 1\n    Received length: 2"}),
                 step("Edited src/receipts/send.ts", "edit", detail={"tool": "Edit", "filePath": "src/receipts/send.ts", "add": 13, "del": 8, "diff": PATCH["src/receipts/send.ts"]}),
                 step("Wrote src/receipts/check.ts", "edit", detail={"tool": "Write", "filePath": "src/receipts/check.ts", "add": 12, "del": 0, "diff": PATCH["src/receipts/check.ts"]}),
                 step("Edited src/receipts/send.test.ts", "edit", detail={"tool": "Edit", "filePath": "src/receipts/send.test.ts", "add": 7, "del": 0, "diff": PATCH["src/receipts/send.test.ts"]}),
                 step("Run pnpm test billing", "command", detail={"tool": "Bash", "command": "pnpm test billing", "exitCode": 0, "output": "PASS src/receipts/send.test.ts (48 tests)\nDuration 1.42s"}),
                 step("Audit webhook retry callers", "subagent", subagent={
                     "status": "done",
                     "type": "Explore",
                     "durationMs": "8400",
                     "steps": [
                         "Search sendReceipt across packages/billing",
                         "Read src/webhooks/stripe.ts",
                         "Check retry backoff in src/jobs/queue.ts",
                     ],
                     "report": "Found 3 callers of sendReceipt. Only the mail timeout path retries without an idempotency key; webhook retries already deduplicate by event.id.",
                 }),
                 step("Edited README.md", "edit")]},
        ],
        "s_migrate": [
            {"id": "m_1", "role": "user", "text": "Let people save more than one address and pick one at checkout.",
             "startedAt": t - 14 * MINUTE, "state": "done"},
            {"id": "m_2", "role": "agent", "model": "Opus 5.5", "startedAt": t - 14 * MINUTE, "workedSeconds": 720,
             "state": "streaming", "text": "The form and the picker are in place, and the saved address is filled in at checkout. "
             "Next I need the new table on staging so I can try it with real rows.", "steps": [
                 step("Read src/checkout/address.tsx", "read"), step("Wrote src/checkout/picker.tsx", "edit"),
                 step("Edited prisma/schema.prisma", "edit"), step("Run pnpm test checkout", "command")]},
        ],
        "s_palette": [
            {"id": "m_1", "role": "user", "text": "Add a dark mode to the reading view. Follow the system setting.",
             "startedAt": t - 16 * MINUTE, "state": "done"},
            {"id": "m_2", "role": "agent", "model": "GPT-5.6", "startedAt": t - 16 * MINUTE, "workedSeconds": 410,
             "state": "streaming", "text": "Text, links and code blocks follow the system now. Photos are the open question: "
             "bright ones glare against the dark page.", "steps": [
                 step("Read src/styles/reading.css", "read"), step("Edited src/styles/reading.css", "edit")]},
        ],
        "s_search": [
            {"id": "m_1", "role": "user", "text": "Search should work with no connection. Keep the index under 20 MB.",
             "startedAt": t - 48 * MINUTE, "state": "done"},
            {"id": "m_2", "role": "agent", "model": "Opus 5.5", "startedAt": t - 48 * MINUTE, "workedSeconds": 1310,
             "state": "done", "text": "Offline search works. The index for the sample library is 14.2 MB, and a query takes about 8 ms "
             "on this Mac.\n\nOne gap: edits made offline are searchable only after the next launch.",
             "steps": [step("Read crates/index/src/lib.rs", "read"), step("Edited crates/index/src/store.rs", "edit"),
                       step("Run cargo test -p index", "command")]},
            {"id": "m_3", "role": "user", "text": "Fix the gap too.", "startedAt": t - 6 * MINUTE, "state": "done"},
            {"id": "m_4", "role": "agent", "model": "Opus 5.5", "startedAt": t - 6 * MINUTE, "workedSeconds": 360,
             "state": "streaming", "text": "I'm writing each edit to the index as it is saved. The old path rebuilt it on launch, "
             "so I'm keeping that only as a repair step.", "steps": [
                 step("Edited crates/index/src/live.rs", "edit"),
                 step("Run cargo test -p index", "command", running=True)]},
            {"id": "q_1", "role": "user", "text": "Also benchmark 50,000 docs before wrapping up.",
             "startedAt": t - 1 * MINUTE, "state": "queued"},
        ],
        "s_media": [
            {"id": "m_1", "role": "user", "text": "Record the checkout transition and export the latency report.",
             "startedAt": t - 10 * MINUTE, "state": "done"},
            {"id": "m_2", "role": "agent", "model": "Opus 5.5", "startedAt": t - 10 * MINUTE, "workedSeconds": 84,
             "state": "done",
             "text": "I recorded the animation and exported the breakdown. Open [Latency report](out/report.html) or inspect `src/receipts/send.ts:14`.\n\n![Checkout animation](out/demo.mp4)\n![After screenshot](shots/after.png)",
             "steps": [
                 step("Run scripts/record-demo.sh", "command", detail={"tool": "Bash", "command": "scripts/record-demo.sh", "output": "Wrote out/demo.mp4\nWrote out/report.html", "exitCode": 0}),
                 step("Wrote out/report.html", "edit", detail={"tool": "Write", "filePath": "out/report.html", "add": 42, "del": 0})]},
        ],
    }
    for s in sessions:
        messages.setdefault(s["id"], [
            {"id": "m_1", "role": "user", "text": s["title"] + ".", "startedAt": s["updatedAt"] - 5 * MINUTE, "state": "done"},
            {"id": "m_2", "role": "agent", "model": (s.get("model") or {}).get("label"), "text": s.get("preview") or "Done.",
             "startedAt": s["updatedAt"] - 5 * MINUTE, "workedSeconds": 290, "state": "done", "steps": []}])
    meta = {
        "s_search": {
            "todos": [
                {"text": "Keep index footprint under 20 MB", "status": "completed"},
                {"text": "Write incremental index updates on save", "status": "completed"},
                {"text": "Verify offline query latency under load", "activeForm": "Running cargo test -p index", "status": "in_progress"},
                {"text": "Add corruption fallback on launch", "status": "pending"},
            ]
        },
        "s_tax": {
            "plan": "# Round tax per line\n\nCompute tax on each line item in integer cents before summing the invoice total, so exported PDFs and Stripe charges always agree.\n\n1. Move rounding into `calcLineTax(cents, rateBps)` in `src/billing/tax.ts`.\n2. Update `sumInvoice` to total line subtotals and line taxes separately.\n3. Add a property test across 1,000 mixed-rate baskets.\n4. Update `InvoiceRow` formatting to show per-line tax.",
        },
    }
    return {"projects": projects, "sessions": sessions, "messages": messages, "meta": meta, "seq": 1, "sent": set(), "spawned": {},
            "notes": {"s_note": {"markdown": NOTE, "version": "v1"}}, "takesNotes": True}


THREE_QUESTIONS = {"id": "ask_3", "questions": [
    {"header": "Photos", "question": "Which photos should dim in dark mode?", "multiSelect": False, "options": [
        {"label": "All of them", "description": "Same 85% brightness everywhere"},
        {"label": "Only bright ones", "description": "Measure each photo when it is uploaded"}]},
    {"header": "Code", "question": "Which code blocks get the dark theme?", "multiSelect": True, "options": [
        {"label": "Inline code"}, {"label": "Code blocks"}, {"label": "Diffs"}]},
    {"header": "Switch", "question": "When should the reading view switch?", "multiSelect": False, "options": [
        {"label": "With the system"}, {"label": "At sunset"}]}]}


def laptop_state():
    """The second Mac: few sessions, one project with the first Mac's name and id."""
    t = now()
    projects = [{"id": "p_store", "name": "storefront", "root": "/Users/sam/code/storefront"},
                {"id": "p_lab", "name": "lab", "root": "/Users/sam/lab"}]
    def session(sid, project, title, age):
        root = next(p["root"] for p in projects if p["id"] == project)
        return {"id": sid, "kind": {"claudeCode": {}}, "cwd": root, "projectID": project, "title": title,
                "status": {"idle": {}}, "createdAt": t - 500 * MINUTE, "updatedAt": t - age * MINUTE,
                "lastSeenAt": t, "pinned": False, "surface": "chat", "model": {"id": "claude-opus-5-5", "label": "Claude Opus 5.5"}}
    sessions = [session("l_bench", "p_lab", "Benchmark the parser on the laptop", 3),
                session("l_store", "p_store", "Try checkout on Safari", 12)]
    messages = {s["id"]: [] for s in sessions}
    return {"projects": projects, "sessions": sessions, "messages": messages, "meta": {}, "seq": 1, "sent": set(), "spawned": {},
            "notes": {}, "takesNotes": True}


def tall_ask(of):
    """Options whose text is taller than a phone, as agents write them."""
    why = ("The header loads the menu code on the first hover, focus or tap. Pages stay around 11 KB until someone opens "
           "a menu, and the first tap is kept, so no menu opens empty.")
    if of == "one":
        return {"id": "ask_one", "questions": [{"header": "Header", "question": "How should the header load its menus?",
                "multiSelect": False, "options": [{"label": "Load on first use", "description": " ".join([why] * 12) + " That is all."}]}]}
    names = ["Load on first use", "Load everywhere", "Load after the page", "Load on fast connections", "Only on product pages",
             "Only for signed-in people", "Keep the old scripts", "Decide later"]
    return {"id": "ask_many", "questions": [
        {"header": "Header", "question": "How should the header load its menus on every page type, from the home page to checkout?",
         "multiSelect": False, "options": [{"label": name, "description": why} for name in names]},
        {"header": "Pages", "question": "Which pages should change first?", "multiSelect": True,
         "options": [{"label": f"Group {i + 1}", "description": why} for i in range(8)]}]}


def icon_png(side=64):
    """A shopfront: an orange square with a striped awning."""
    def pixel(x, y):
        if 14 <= y < 30 and 10 <= x < 54:
            return (255, 255, 255) if (x - 10) // 9 % 2 == 0 else (255, 214, 184)
        if 30 <= y < 52 and 14 <= x < 50 and not (36 <= x < 45 and y >= 36):
            return (255, 255, 255)
        return (226, 98, 38)
    return png(side, pixel)


def png(side, pixel):
    rows = b"".join(b"\0" + bytes(c for x in range(side) for c in pixel(x, y)) for y in range(side))
    chunk = lambda kind, data: struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", side, side, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def shot_png(n, side=160):
    """A made-up screenshot: a window with a coloured bar and lines of text. The colour goes by `n`."""
    bar = [(64, 120, 242), (236, 112, 60), (44, 160, 104), (150, 96, 220)][n % 4]
    def pixel(x, y):
        if y < 36:
            return bar
        return (196, 200, 208) if (y - 52) % 24 < 8 and 16 <= x < 144 - (y * 7) % 60 and y >= 52 else (250, 250, 252)
    return png(side, pixel)


TABLES_REPLY = """Both webhooks are wired up now. Where each rule lives:

| Area | Rules |
|---|---|
| Sync | <ul><li>A change fires no `records/update` event, so the nightly sweep stays.</li><li>One change can fire several webhooks; keep the **first**.</li></ul> |
| Retries | <ol start="2"><li>Wait 30 seconds.</li><li>Check the outbox<ul><li>sent: stop</li><li>missing: send again</li></ul></li></ol> |
| Owner | Payments team<br>Backup: Platform |

Per provider:

| Provider | Events | Signing | Retries | Owner |
|---|---|---|---|---|
| Stripe | <ul><li>`charge.refunded`</li><li>`invoice.paid`</li></ul> | HMAC, rotated monthly | 3 tries over an hour | Payments team |
| Shopify | `orders/create` | HMAC per shop | none, polled nightly | Platform<br>on call: Lee |

Nothing else changed."""

LONG_REPLY = """Here is where the time goes. The list asks for every row, sorts them, and only then keeps the first page, so the
cost grows with the history rather than with the screen. I moved the cut before the sort.

- `rows.prefix(40)` comes first now, and the sort runs on those.
- The cache is keyed by page, so scrolling back up reads nothing.

```swift
let page = rows.prefix(40).sorted(by: \\.date)
```

That brings the first page from 410 ms to 6 ms on the sample library."""

CODE_DRAFT = """```text
Subject: Receipts are fixed

Hi Sam, a few of your customers got the same receipt twice last week. That is fixed now: a slow reply from the mail provider no longer sends a second copy.

Nobody was charged twice. If you like, we can write to the 212 people who got two copies.
```"""

CODE_REPLY = f"""Here is the email, and the change behind it.

{CODE_DRAFT}

The change itself:

```ts
await mail.send(receipt, {{ idempotencyKey: `receipt-${{order.id}}`, timeout: 10_000, retryOn: ["refused", "unavailable"] }})
```

The same check runs in both places:

```sh
pnpm test billing --filter receipts --reporter verbose --bail --run-in-band
```

```sh
pnpm test billing --filter receipts --reporter verbose --bail --run-in-band
```

A few lines that are hard to wrap:

```text
tab:\tcafé, naïve, résumé, déjà vu, über, Ærøskøbing
全角の文字も折り返します。全角の文字も折り返します。全角の文字も折り返します。

supercalifragilisticexpialidocious_and_then_some_more_words_without_any_space_at_all_to_break_on
{" ".join(f"word{i}" for i in range(500))}
```

Blocks whose lines fit do not wrap:

```sh
pnpm install
pnpm test
```"""

BUSY = "This conversation is running in another app on your Mac. Close it there first."
NO_FILES = "Diri on your Mac is missing its files for build-box. Install Diri again to fix it."

FEATURES = ["messages", "approvals", "ask", "stop", "sendOnce", "models", "projects", "diffFiles", "settle", "upload", "rowDetail",
            "notes", "projectIcons", "chatModel", "preview", "todos", "plan", "toolDetails", "history", "folders",
            "approvalPreview", "triage", "chatPermission", "subagents", "usage", "queuedControl", "files", "chatSpeed", "skills", "uploadFiles", "schedules", "newProject", "login", "accounts",
            "mentions", "diffComments", "sideChat", "branch", "spaces"]
NEW_KEYS = {"surface", "model", "preview", "activity", "turnStartedAt", "changes", "settled", "error",
            "approval", "approvalCount", "ask", "permMode", "snoozedUntil", "steerOk", "queueHeld", "sideChat"}

SIDE_ANSWER = """Only dropped connections are tried again:

- a **timeout** or a closed socket waits 1 s, 2 s, then 4 s
- a `500` comes back to the caller as it is

`fetchWithRetry` never repeats a `POST` without an idempotency key."""

# What each agent runs on "/", and the skills ":" puts into the message.
COMMANDS = {
    "claude": [
        {"name": "review", "description": "Review the changes on this branch", "argumentHint": "[branch]", "builtin": True},
        {"name": "compact", "description": "Shorten the conversation so far, keeping what matters", "argumentHint": "[what to keep]", "builtin": True},
        {"name": "context", "description": "Show what fills the context window", "builtin": True},
        {"name": "init", "description": "Write a CLAUDE.md that describes this project", "builtin": True},
        {"name": "deploy", "description": "Ship the storefront to staging, then to production once the smoke tests pass", "skill": True},
        {"name": "release-notes", "description": "Write release notes from the merged pull requests", "skill": True, "userInvocationOnly": True},
        {"name": "store:refund", "description": "Refund an order in the test shop", "argumentHint": "<order>", "skill": True},
    ],
    "codex": [
        {"name": "review", "description": "Review the changes on this branch", "builtin": True},
        {"name": "lint", "description": "Fix what the linter reports", "skill": True},
    ],
    "gemini": [{"name": "stats", "description": "Show token use for this chat", "builtin": True}],
}
# What "@" finds: agents by name, then what the project holds.
AGENTS = [("@Opus", "Opus 5.5", "claude"), ("@Sonnet", "Sonnet 5.5", "claude"), ("@GPT", "GPT-5.6", "codex"), ("@Gemini", "Gemini Neon", "gemini")]
PROJECT_FILES = [*PATCH, "package.json", "src/billing/tax.ts", "src/billing/invoice.ts", "src/checkout/AddressForm.tsx", "src/jobs.ts", "src/mail.ts",
                 "src/receipts/render.tsx", "prisma/schema.prisma",
                 "packages/storefront-components/src/navigation/mega-menu/MegaMenuColumnWithFeaturedCollection.stories.tsx"]
PROJECT_FOLDERS = sorted({p[:i + 1] for p in PROJECT_FILES for i, c in enumerate(p) if c == "/"})

SKILLS = {
    "accessibility": ("Check a screen with VoiceOver, larger text and more contrast", "Open the screen with VoiceOver on and read every control aloud."),
    "deploy": ("Ship the storefront to staging, then to production once the smoke tests pass",
               "Deploy the storefront:\n\n1. Run `pnpm test` and stop if anything fails.\n2. Deploy to staging and run the smoke tests.\n3. Ask me before going to production."),
    "release-notes": ("Write release notes from the merged pull requests", "List the pull requests merged since the last tag, then write one line for each."),
    "tidy": ("Remove dead code without changing what the app does", "Remove code nothing calls. Change no behavior."),
}

REPORT_HTML = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Checkout Latency Report</title>
<style>
  :root { color-scheme: light dark; font-family: -apple-system, BlinkMacSystemFont, sans-serif; }
  body { margin: 0; padding: 20px; background: Canvas; color: CanvasText; }
  h1 { font-size: 20px; font-weight: 600; margin: 0 0 6px; }
  p.sub { color: GrayText; font-size: 13px; margin: 0 0 20px; }
  .grid { display: grid; grid-template-columns: repeat(3, 1fr); gap: 10px; margin-bottom: 20px; }
  .stat { padding: 12px; border-radius: 10px; border: 1px solid color-mix(in srgb, CanvasText 12%, transparent); }
  .stat .v { font-size: 22px; font-weight: 600; font-variant-numeric: tabular-nums; }
  .stat .k { font-size: 12px; color: GrayText; margin-top: 2px; }
  table { width: 100%; border-collapse: collapse; font-size: 13px; }
  th, td { text-align: left; padding: 8px 6px; border-bottom: 1px solid color-mix(in srgb, CanvasText 10%, transparent); }
  th { color: GrayText; font-weight: 500; }
  td.num { text-align: right; font-variant-numeric: tabular-nums; }
</style>
</head>
<body>
  <h1>Checkout Latency Report</h1>
  <p class="sub">p50 / p95 across 1,000 test orders on staging</p>
  <div class="grid">
    <div class="stat"><div class="v">18 ms</div><div class="k">p50 send</div></div>
    <div class="stat"><div class="v">42 ms</div><div class="k">p95 send</div></div>
    <div class="stat"><div class="v">0</div><div class="k">Duplicates</div></div>
  </div>
  <table>
    <thead><tr><th>Step</th><th style="text-align:right">Before</th><th style="text-align:right">After</th></tr></thead>
    <tbody>
      <tr><td>Validate basket</td><td class="num">14 ms</td><td class="num">4 ms</td></tr>
      <tr><td>Write idempotency key</td><td class="num">28 ms</td><td class="num">6 ms</td></tr>
      <tr><td>Queue receipt email</td><td class="num">410 ms</td><td class="num">8 ms</td></tr>
    </tbody>
  </table>
</body>
</html>
"""

def fixture_mp4_bytes():
    import os
    here = os.path.dirname(os.path.abspath(__file__))
    cand = os.path.normpath(os.path.join(here, "..", "..", "diri-odin", "src", "testdata", "media", "count.mp4"))
    if os.path.isfile(cand):
        with open(cand, "rb") as fp:
            return fp.read()
    return b"\x00\x00\x00\x18ftypisom\x00\x00\x02\x00isomiso2mp41"

def fixture_workspace_files():
    return [
        ("out/demo.mp4", "video", "video/mp4", fixture_mp4_bytes(), "untracked"),
        ("out/report.html", "html", "text/html; charset=utf-8", REPORT_HTML.encode(), "untracked"),
        ("shots/after.png", "image", "image/png", shot_png(0), "added"),
        ("README.md", "markdown", "text/markdown; charset=utf-8", NOTE.encode(), "modified"),
        ("src/receipts/send.ts", "code", "text/plain; charset=utf-8",
         ("import { mail } from '../mail'\n\n" + "\n".join(l[1:] if l[:1] in " +-" else l for l in PATCH["src/receipts/send.ts"].splitlines() if not l.startswith("@@"))).encode(),
         "modified"),
    ]


class Fixture:
    settled = 0

    def __init__(self, today, laptop=False):
        self.today = today
        self.laptop = laptop
        self.lock = threading.RLock()
        self.listeners = []
        self.down_until = 0
        self.rules = {}  # path -> list of ("fail", status) / ("slow", seconds), used up in order
        self.served = {}  # path -> requests answered with 200
        self.uploads = []  # the name each came under, "" for a picture
        self.streams = 0  # bumped to end every open event stream
        self.state = build_state(Fixture.settled, laptop)

    def rule(self, path):
        with self.lock:
            queue_ = self.rules.get(path)
            return queue_.pop(0) if queue_ else None

    def session(self, sid):
        return next((s for s in self.state["sessions"] if s["id"] == sid), None)

    def public(self, session):
        s = copy.deepcopy(session)
        for key in ("refuses", "login", "ran", "done"):
            s.pop(key, None)
        if s.get("surface") == "chat" and s["kind"] == {"claudeCode": {}}:
            s["sideChat"] = True
        if self.today:
            for key in NEW_KEYS:
                s.pop(key, None)
        return s

    def write_note(self, sid, markdown):
        s = self.session(sid)
        self.state["notes"][sid] = {"markdown": markdown, "version": f"v{time.time_ns()}"}
        first = markdown.split("\n")[0]
        s["title"] = (first[2:].strip() if first.startswith("# ") else "") or "Untitled"
        s["updatedAt"] = s["lastSeenAt"] = now()
        self.row(sid)
        return self.state["notes"][sid]["version"]

    def side(self, sid):
        """A chat's side chat, as `phone_side.odin` answers it."""
        s = self.session(sid)
        chat = self.state.setdefault("side", {}).setdefault(sid, {"seq": 0, "items": []})
        return {"seq": chat["seq"], "items": copy.deepcopy(chat["items"]),
                "model": copy.deepcopy(chat.get("model") or {"provider": "claude", **s.get("model", {})})}

    def side_ask(self, sid, body):
        chat = self.side(sid) and self.state["side"][sid]
        items = chat["items"]
        if any(x["id"] == body["id"] for x in items):
            return self.side(sid)
        if items and items[-1]["state"] == "waiting":
            return {"error": "Still answering the last question"}, 409
        if items and items[-1]["id"] == body.get("again"):
            items.pop()
        item = {"id": body["id"], "question": body["question"], "agent": "claude", "state": "waiting"}
        if body.get("quote"):
            item["quote"] = body["quote"]
        items.append(item)
        self.state["seq"] += 1
        chat["seq"] = self.state["seq"]
        failed = "fail" in item["question"] and not body.get("again")

        def run():
            time.sleep(2.5)
            with self.lock:
                item.update({"state": "failed", "error": "Claude couldn't answer."} if failed else {"state": "done", "answer": SIDE_ANSWER})
                self.state["seq"] += 1
                chat["seq"] = self.state["seq"]
                self.publish("side", self.side(sid), sid)

        threading.Thread(target=run, daemon=True).start()
        self.publish("side", self.side(sid), sid)
        return self.side(sid)

    def branch(self, s, what, body):
        """Forks, retries and edits, as `phone_branch.odin` does them."""
        sid, log = s["id"], self.state["messages"][s["id"]]
        done = self.state.setdefault("branched", {})
        if body["id"] in done:
            return done[body["id"]]
        if "working" in s["status"]:
            return {"error": "The agent is still working in this chat"}, 409
        at = next((i for i, m in enumerate(log) if m["id"] == body.get("message")), None if body.get("message") else len(log) - 1)
        if at is None:
            return {"error": "That message isn't in the chat any more"}, 409
        if what == "fork":
            keep = at if body.get("message") and log[at]["role"] == "user" else at + 1
            new = {**copy.deepcopy(s), "id": f"s_fork{len(done)}", "title": s["title"].removesuffix(" (fork)") + " (fork)", "updatedAt": now()}
            self.state["sessions"].insert(self.state["sessions"].index(s), new)
            self.state["messages"][new["id"]] = copy.deepcopy(log[:keep])
            self.row(new["id"])
            done[body["id"]] = self.public(new)
            return done[body["id"]]
        while at > 0 and log[at]["role"] != "user":
            at -= 1
        old = log[at]
        message = {**old, "id": f"m_{time.time_ns()}", "startedAt": now()}
        if what == "edit":
            message["text"] = body["text"]
            message["attachments"] = [{"name": f"{i + 1}.png", "url": x if x.startswith("/") else f"/api/session/{sid}/attachment/{message['id']}/{i}"}
                                      for i, x in enumerate(body.get("attachments") or [])]
        for gone in log[at:]:
            self.state["seq"] += 1
            self.publish("removed", {"id": gone["id"], "seq": self.state["seq"]}, sid)
        log[at:] = [message]
        self.changed(sid, message)
        self.agent_turn(sid, "Starting again from there.")
        done[body["id"]] = {"ok": True}
        return {"ok": True}

    def publish(self, event, data, sid=None):
        for q, wanted in list(self.listeners):
            if wanted == sid:
                q.put((event, data))

    def changed(self, sid, message=None):
        self.state["seq"] += 1
        if message:
            self.publish("message", message, sid)
        self.publish("session", self.public(self.session(sid)), sid)
        self.row(sid)

    def row(self, sid):
        """Odin sends the whole row with an event; 1.0 only says which one."""
        s = self.session(sid)
        if self.today:
            return self.publish("updated", {})
        if s is None:
            return self.publish("session.removed", {"seq": 1, "params": {"sessionID": sid}})
        return self.publish("session.updated", {"seq": 1, "params": {"session": self.public(s)}})

    def add_long(self):
        if self.session("s_long"):
            return
        t = now()
        for sid, title, paged in (("s_long", "Speed up the long lists", False), ("s_long_paged", "Speed up the long lists, paged", True)):
            self.state["sessions"].insert(0, {
                "id": sid, "kind": {"claudeCode": {}}, "cwd": "/Users/sam/code/storefront", "projectID": "p_store", "title": title,
                "status": {"idle": {}}, "createdAt": t - 900 * MINUTE, "updatedAt": t, "lastSeenAt": t, "pinned": False,
                "surface": "chat", "model": {"id": "claude-opus-5-5", "label": "Claude Opus 5.5"}, "paged": paged})
            self.state["messages"][sid] = long_chat()
            self.row(sid)

    def add_pictures(self):
        """A chat whose messages carry pictures, most of them with no words."""
        if self.session("s_pictures"):
            return
        t, sid = now(), "s_pictures"
        self.state["sessions"].insert(0, {
            "id": sid, "kind": {"claudeCode": {}}, "cwd": "/Users/sam/code/storefront", "projectID": "p_store",
            "title": "Tidy the settings page", "status": {"idle": {}}, "createdAt": t - 90 * MINUTE, "updatedAt": t,
            "lastSeenAt": t, "pinned": False, "surface": "chat", "model": {"id": "claude-opus-5-5", "label": "Claude Opus 5.5"}})
        log = self.state["messages"][sid] = []

        def says(text, *names, state="done"):
            mid = f"m_{len(log) + 1}"
            # Only pictures of a sent message have an address, as on a real Mac.
            files = [{"name": name, **({"url": f"/api/session/{sid}/attachment/{mid}/{i}"}
                                       if state == "done" and name.endswith(".png") else {})} for i, name in enumerate(names)]
            log.append({"id": mid, "role": "user", "text": text, "startedAt": t - 60 * MINUTE, "state": state,
                        **({"attachments": files} if files else {})})

        def answers(text):
            log.append({"id": f"m_{len(log) + 1}", "role": "agent", "model": "Opus 5.5", "text": text, "steps": [],
                        "startedAt": t - 60 * MINUTE, "workedSeconds": 40, "state": "done"})

        says("[Image 1]", "menu.png")
        answers("The menu is cut off at the top. I moved it down by its own height.")
        says("[Image 1] [Image 2]\n[Image 3]", "menu.png", "footer.png", "wide.png")
        answers("All three line up now.")
        says("Make [Image 1] look like [Image 2]", "menu.png", "footer.png")
        says("", "from-phone.png")
        says("[Image 1]", "gone.png")
        answers("I can't open that last one.")
        says("[Image 1]", "menu.png", state="queued")
        self.row(sid)

    def add_code(self):
        if self.session("s_code"):
            return
        t = now()
        self.state["sessions"].insert(0, {
            "id": "s_code", "kind": {"claudeCode": {}}, "cwd": "/Users/sam/code/storefront", "projectID": "p_store",
            "title": "Write to customers about receipts", "status": {"idle": {}}, "createdAt": t - 30 * MINUTE, "updatedAt": t,
            "lastSeenAt": t, "pinned": False, "surface": "chat", "model": {"id": "claude-opus-5-5", "label": "Claude Opus 5.5"}})
        self.state["messages"]["s_code"] = [
            {"id": "m_1", "role": "user", "text": "Draft an email to customers about the double receipts.",
             "startedAt": t - 6 * MINUTE, "state": "done"},
            {"id": "m_2", "role": "agent", "model": "Opus 5.5", "text": CODE_REPLY, "startedAt": t - 6 * MINUTE,
             "workedSeconds": 48, "state": "done", "steps": []},
            {"id": "m_3", "role": "user", "text": "Send me the draft again.", "startedAt": t - 2 * MINUTE, "state": "done"},
            {"id": "m_4", "role": "agent", "model": "Opus 5.5", "text": CODE_DRAFT, "startedAt": t - 2 * MINUTE,
             "workedSeconds": 3, "state": "done", "steps": []},
        ]
        self.row("s_code")

    def add_signed_out(self):
        if self.session("s_signin"):
            return
        t = now()
        self.state["sessions"].insert(0, {
            "id": "s_signin", "kind": {"claudeCode": {}}, "cwd": "/Users/sam/code/storefront", "projectID": "p_store",
            "title": "Round prices to the cent", "status": {"idle": {}}, "createdAt": t - 5 * MINUTE, "updatedAt": t, "lastSeenAt": t,
            "pinned": False, "surface": "chat", "model": {"id": "claude-opus-5-5", "label": "Claude Opus 5.5"}})
        self.state["messages"]["s_signin"] = [
            {"id": "m_1", "role": "user", "text": "Round every price in the cart to the cent.", "startedAt": t - 2 * MINUTE, "state": "done"},
            {"id": "m_2", "role": "agent", "model": "Opus 5.5", "text": "", "startedAt": t - 2 * MINUTE, "state": "failed", "steps": [],
             "error": "Not logged in · Please run /login", "signIn": {"agent": "claude", "name": "Claude"}}]
        self.row("s_signin")

    def add_tables(self):
        if self.session("s_tables"):
            return
        t = now()
        self.state["sessions"].insert(0, {
            "id": "s_tables", "kind": {"claudeCode": {}}, "cwd": "/Users/sam/code/storefront", "projectID": "p_store",
            "title": "Webhook rules", "status": {"idle": {}}, "createdAt": t - 30 * MINUTE, "updatedAt": t, "lastSeenAt": t,
            "pinned": False, "surface": "chat", "model": {"id": "claude-opus-5-5", "label": "Claude Opus 5.5"}})
        self.state["messages"]["s_tables"] = [
            {"id": "m_1", "role": "user", "text": "Where do the webhook rules live?", "startedAt": t - 30 * MINUTE, "state": "done"},
            {"id": "m_2", "role": "agent", "model": "Opus 5.5", "text": TABLES_REPLY, "startedAt": t - 29 * MINUTE,
             "workedSeconds": 50, "state": "done", "steps": []}]
        self.row("s_tables")

    def agent_turn(self, sid, text, pause=0.25, chunk=4, wait=2):
        """A short made-up turn, so sending something looks alive."""
        with self.lock:
            s = self.session(sid)
            s.update(status={"working": {}}, activity="Read the code", turnStartedAt=now(), updatedAt=now())
            for key in ("approval", "ask", "needsInput", "approvalCount"):
                s.pop(key, None)
            log = self.state["messages"][sid]
            last = log[-1]
            if not (last["role"] == "agent" and last["state"] == "streaming"):
                last = {"id": f"m_{len(log) + 1}", "role": "agent", "model": (s.get("model") or {}).get("label"),
                        "text": "", "steps": [], "startedAt": now(), "state": "streaming"}
                log.append(last)
            last["steps"].append(step("Read the code", "read", running=True))
            self.changed(sid, last)

        def run():
            time.sleep(wait)
            base = last["text"] + ("\n\n" if last["text"] else "")
            words = text.split(" ")
            for i in range(0, len(words), chunk):
                with self.lock:
                    for one in last["steps"]:
                        one.pop("running", None)
                    last["text"] = base + " ".join(words[: i + chunk])
                    self.changed(sid, last)
                time.sleep(pause)
            with self.lock:
                last["state"] = "done"
                last["workedSeconds"] = (now() - last["startedAt"]) // 1000
                s.update(status={"idle": {}}, updatedAt=now(), preview=words and text)
                s.pop("activity", None)
                s.pop("turnStartedAt", None)
                self.changed(sid, last)
                self.publish("turn_finished", {"sessionID": sid, "turn": 1, "spoken": None})

        threading.Thread(target=run, daemon=True).start()


def terminal_lines(session):
    def line(*runs):
        return {"runs": [dict(t=t, **({"fg": fg} if fg is not None else {}), **({"a": a} if a else {})) for t, fg, a in runs]}

    if "login" in session:
        return [line(("~ ", 4, 0)), line(("$ ", 8, 0), ("claude auth login && exit", None, 0)),
                line(("Opening browser to sign in…", None, 0)), line()]
    if "shell" in session["kind"]:
        return [line(("~/code/storefront ", 4, 0), ("main", 2, 0)), line(("$ ", 8, 0), ("pnpm dev", None, 0)), line(),
                line(("  VITE ", 2, 1), ("v8.1.0  ready in 412 ms", None, 0)), line(),
                line(("  ➜  ", 2, 0), ("Local:   ", None, 1), ("http://localhost:5173/", 6, 0)),
                line(("  ➜  ", 2, 0), ("Network: ", None, 1), ("use --host to expose", 8, 0)), line()]
    out = [line(("> ", 8, 0), (session["title"], None, 1)), line()]
    if "needsInput" in session["status"] and session.get("needsInput"):
        need = session["needsInput"]
        out += [line(("● ", 2, 0), ("The form and the picker are in place.", None, 0)), line(),
                line(("╭" + "─" * 76 + "╮", 3, 0)),
                line(("│ ", 3, 0), (need["promptExcerpt"].ljust(75), None, 1), ("│", 3, 0)),
                line(("│ ", 3, 0), ("Do you want to proceed?".ljust(75), None, 0), ("│", 3, 0))]
        for i, o in enumerate(need["options"]):
            out.append(line(("│ ", 3, 0), ((("❯ " if i == 0 else "  ") + f"{i + 1}. {o}").ljust(75), 4 if i == 0 else None, 0), ("│", 3, 0)))
        out.append(line(("╰" + "─" * 76 + "╯", 3, 0)))
        return out
    text = REPLY if session["id"] == "s_receipts" else session.get("preview") or "Working through the list."
    import textwrap
    first = True
    for paragraph in text.split("\n"):
        for wrapped in textwrap.wrap(paragraph, 96) or [""]:
            out.append(line(("● " if first else "  ", 2, 0), (wrapped, None, 0)))
            first = False
    return out + [line(), line(("─" * 98, 8, 0)), line(("❯ ", None, 0)), line(("─" * 98, 8, 0)),
                  line(("  ? for shortcuts", 8, 0))]


def history_size(session):
    return 600 if session["id"] == "s_logs" else 0


def log_line(i):
    return {"runs": [{"t": f"12:{i // 60 % 60:02}:{i % 60:02} ", "fg": 8}, {"t": f"GET /search?page={i} 200"}]}


PREVIEW_SERVERS = {
    "s_receipts": [{"port": 5173, "title": "Storefront", "everywhere": False}],
    "s_shell": [{"port": 5173, "title": "Storefront", "everywhere": False},
                {"port": 6006, "title": "Storybook", "everywhere": True}],
}
PREVIEW_LOADS = {"orders": 0}
PREVIEW_STYLE = b"""body{font:17px -apple-system,sans-serif;margin:32px 22px;color:#1d1d1f}
h1{font-size:26px;margin:0 0 6px}p{color:#555;margin:0 0 22px}a{color:#0a66c2}
ul{padding:0;list-style:none}li{padding:12px 0;border-bottom:1px solid #eee;display:flex;justify-content:space-between}
@media (prefers-color-scheme:dark){body{background:#111;color:#eee}p{color:#aaa}li{border-color:#333}}"""


def preview_page(port, path):
    """A storefront's dev server: a page, an asset, a redirect and a page that counts its loads."""
    page = lambda title, inner: ("<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width'>"
                                 f"<title>{title}</title><link rel=stylesheet href=/style.css>{inner}").encode()
    if path == "/":
        return 200, "text/html; charset=utf-8", page("Storefront", (
            "<h1>Storefront</h1><p>Spring collection, 24 items.</p>"
            f"<a id=orders href='http://localhost:{port}/orders'>Recent orders</a> &middot; <a href=/old-orders>Old link</a>")), ""
    if path == "/style.css":
        return 200, "text/css", PREVIEW_STYLE, ""
    if path == "/old-orders":
        return 302, "text/plain", b"", f"Location: http://localhost:{port}/orders\r\n"
    if path == "/orders":
        PREVIEW_LOADS["orders"] += 1
        rows = "".join(f"<li><span>Order {1040 + i}</span><span>${(i * 37) % 90 + 12}.00</span></li>" for i in range(6))
        return 200, "text/html; charset=utf-8", page("Orders", (
            f"<h1>Recent orders</h1><p id=loads>Loaded {PREVIEW_LOADS['orders']} time{'' if PREVIEW_LOADS['orders'] == 1 else 's'}</p><ul>{rows}</ul><a href=/>Back to the shop</a>")), ""
    return 404, "text/plain", b"not found", ""


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    fixture: Fixture

    def log_message(self, *args):
        pass

    def reply(self, value, status=200):
        body = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def picture(self, body):
        self.send_response(200)
        self.send_header("Content-Type", "image/png")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def sse(self, events, sid=None):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        q = queue.Queue()
        entry = (q, sid)
        self.fixture.listeners.append(entry)
        generation = self.fixture.streams
        try:
            for name, data in events:
                self.wfile.write(f"event: {name}\ndata: {json.dumps(data)}\n\n".encode())
            self.wfile.flush()
            while True:
                if time.time() < self.fixture.down_until or self.fixture.streams != generation:
                    return
                try:
                    name, data = q.get(timeout=1)
                    self.wfile.write(f"event: {name}\ndata: {json.dumps(data)}\n\n".encode())
                except queue.Empty:
                    self.wfile.write(b": still here\n\n")
                self.wfile.flush()
        except OSError:
            pass
        finally:
            self.fixture.listeners.remove(entry)

    def handle_any(self, method):
        f = self.fixture
        url = urlsplit(self.path)
        query = {k: v[0] for k, v in parse_qs(url.query).items()}
        parts = [unquote(p) for p in url.path.strip("/").split("/")]
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b""
        try:
            body = json.loads(raw) if raw else {}
        except ValueError:
            body = {}
        if parts[0] == "fixture":
            if parts[1] == "reset":
                with f.lock:
                    f.rules, f.served, f.uploads = {}, {}, []
                    f.state = build_state(Fixture.settled, f.laptop)
                    PREVIEW_LOADS["orders"] = 0
                f.publish("updated", {})
            elif parts[1] == "note":  # someone edits it on the Mac
                with f.lock:
                    f.write_note(body["id"], body["markdown"])
            elif parts[1] == "takes-notes":
                f.state["takesNotes"] = bool(body.get("on"))
            elif parts[1] == "lacks":
                f.state["lacks"] = body.get("features", [])
            elif parts[1] == "side-model":
                sid = body["sid"]
                f.side(sid)
                f.state["side"][sid]["model"] = {"id": body["model"], "label": body["model"]}
            elif parts[1] == "empty-models":
                f.state["emptyModels"] = body["on"]
            elif parts[1] == "models-of":
                f.state["modelsOf"] = body.get("provider")
            elif parts[1] == "down":
                f.down_until = time.time() + float(body.get("seconds", 10))
            elif parts[1] == "fail":
                with f.lock:
                    f.rules.setdefault(body["path"], []).extend([("fail", int(body.get("status", 503)))] * int(body.get("times", 1)))
            elif parts[1] == "slow":
                with f.lock:
                    f.rules.setdefault(body["path"], []).extend([("slow", float(body.get("seconds", 3)))] * int(body.get("times", 1)))
            elif parts[1] == "drop-streams":
                f.streams += 1
            elif parts[1] == "tall-ask":
                with f.lock:
                    ask = tall_ask(body.get("of", "many"))
                    f.session(body["id"]).update(ask=ask, status={"needsInput": {"_0": "question"}}, updatedAt=now(),
                                                 needsInput={"kind": "question", "summary": ask["questions"][0]["question"]})
                    f.changed(body["id"])
            elif parts[1] == "quiet":
                with f.lock:
                    f.session(body["id"])["title"] = body["title"]
            elif parts[1] == "many":
                with f.lock:
                    t, base = now(), len(f.state["sessions"])
                    for i in range(int(body.get("count", 100))):
                        f.state["sessions"].append({
                            "id": f"s_many_{base + i}", "kind": {"claudeCode": {}}, "cwd": "/Users/sam/code/field-notes",
                            "projectID": "p_site", "title": f"Batch job {i + 1}", "status": {"idle": {}},
                            "createdAt": t - 900 * MINUTE, "updatedAt": t - (600 + i) * MINUTE, "lastSeenAt": t,
                            "pinned": False, "surface": "chat"})
                f.publish("sidebar", {})
            elif parts[1] == "ask":
                with f.lock:
                    s = f.session(body["id"])
                    ask = body.get("ask", THREE_QUESTIONS)
                    if ask:
                        s.update(ask=ask, status={"needsInput": {"_0": "question"}}, updatedAt=now(),
                                 needsInput={"kind": "question", "summary": ask["questions"][0]["question"]})
                    else:
                        s.update(status={"idle": {}}, updatedAt=now())
                        for key in ("ask", "needsInput"):
                            s.pop(key, None)
                    f.changed(body["id"])
            elif parts[1] == "answers":
                return self.reply(f.state.get("answers", []))
            elif parts[1] == "long":  # a long chat, whole or paged like a real Mac
                with f.lock:
                    f.add_long()
            elif parts[1] == "pictures":  # a chat with messages that are only pictures
                with f.lock:
                    f.add_pictures()
            elif parts[1] == "code":  # a chat of code blocks with long lines
                with f.lock:
                    f.add_code()
            elif parts[1] == "signed-out":
                with f.lock:
                    f.add_signed_out()
            elif parts[1] == "tables":  # lists and line breaks in table cells
                with f.lock:
                    f.add_tables()
                if body.get("stream"):
                    f.agent_turn("s_tables", TABLES_REPLY, pause=0.05, chunk=2, wait=0)
            elif parts[1] == "stream":  # a long reply arrives a few words at a time
                f.agent_turn(body.get("sid", "s_long"), body.get("text") or " ".join(LONG_REPLY for _ in range(int(body.get("repeat", 3)))),
                             pause=float(body.get("pause", 0.05)), chunk=int(body.get("chunk", 3)), wait=0)
            elif fixture_tasks.fixture(f, parts[1], body) or fixture_spaces.fixture(f, parts[1], body):
                pass
            elif parts[1] == "patch":  # the file changes on the Mac, or has no changes left
                with f.lock:
                    changed = f.state.setdefault("patches", {})
                    if body.get("patch") is None:
                        changed.pop(body["path"], None)
                    else:
                        changed[body["path"]] = body["patch"]
            elif parts[1] == "agent-terminal":
                with f.lock:
                    if not f.session("s_term"):
                        t = now()
                        f.state["sessions"].insert(0, {
                            "id": "s_term", "kind": {"claudeCode": {}}, "cwd": "/Users/sam/code/storefront", "projectID": "p_store",
                            "title": "Receipts in a terminal", "status": {"idle": {}}, "createdAt": t - 30 * MINUTE, "updatedAt": t,
                            "lastSeenAt": t, "pinned": False, "surface": "terminal", "changes": {"files": 4, "added": 37, "removed": 10}})
                        f.state["messages"]["s_term"] = []
                f.publish("sidebar", {})
            elif parts[1] == "sent":
                return self.reply(f.state.get("sends", []))
            elif parts[1] == "log":
                return self.reply(f.served)
            elif parts[1] == "uploads":  # the names files came under, "" for a picture
                return self.reply(f.uploads)
            return self.reply({"ok": True})
        if time.time() < f.down_until:
            self.close_connection = True
            self.connection.close()
            return None
        rule = f.rule(url.path)
        if rule and rule[0] == "slow":
            time.sleep(rule[1])
        elif rule and rule[0] == "fail":
            if rule[1] == 0:
                self.close_connection = True
                self.connection.close()
                return None
            return self.reply({"error": "the Mac is busy"}, rule[1])
        if self.headers.get("X-Diri-Token") != TOKEN:
            return self.reply({"error": "not paired"}, 401)
        with f.lock:
            handled = self.route(method, parts, query, body)
        if callable(handled):
            with f.lock:
                f.served[url.path] = f.served.get(url.path, 0) + 1
            return handled()
        value, status = handled if isinstance(handled, tuple) else (handled, 200)
        if status == 200:
            with f.lock:
                f.served[url.path] = f.served.get(url.path, 0) + 1
        return self.reply(value, status)

    def route(self, method, parts, query, body):
        f = self.fixture
        new = not f.today
        missing = ({"error": "no such endpoint"}, 404)
        if new and (tasks := fixture_tasks.route(self, method, parts, body)):
            return tasks
        if new and (spaces := fixture_spaces.route(self, method, parts, body)):
            return spaces
        match (method, parts):
            case ("GET", ["api", "health"]):
                return {"ok": True, "host": "Laptop" if f.laptop else "Studio", "daemon": "connected",
                        **({"app": "odin", "features": [x for x in FEATURES if (x != "notes" or f.state["takesNotes"]) and x not in f.state.get("lacks", [])]} if new else {})}
            case ("GET", ["api", "sessions"]):
                return {"host": "Laptop" if f.laptop else "Studio", "projects": f.state["projects"],
                        "sessions": [f.public(s) for s in f.state["sessions"] if new or not s.get("settled")],
                        **({"spaces": fixture_spaces.listed(f.state)} if new and f.state.get("spaces") else {}),
                        "sidebar": {"projectOrder": [p["id"] for p in f.state["projects"]],
                                    "sessionOrder": [s["id"] for s in f.state["sessions"]],
                                    "pinnedSessions": [], "pinnedProjects": [], "reorderable": True}}
            case ("GET", ["api", "events"]):
                return lambda: self.sse([("ready", {})])
            case ("GET", ["api", "agents"]):
                return {"agents": [{"kind": k, "binary": k, "path": f"/usr/local/bin/{k}"}
                                   for k in ("claude-code", "codex", "gemini", "shell")]}
            case ("GET", ["api", "hosts"]):
                return {"hosts": [
                    {"id": "h_box", "name": "build-box", "defaultCwd": "~/code/storefront"},
                    {"id": "h_gpu", "name": "gpu-dev", "defaultCwd": "~/ml"},
                ]}
            case ("GET", ["api", "directories"]):
                return {"path": query.get("path", "~"), "parent": "/Users/sam", "truncated": False,
                        "entries": [{"name": p["name"], "path": p["root"]} for p in f.state["projects"]]}
            case (_, ["api", "accounts", *rest]) if new:
                return self.accounts(method, rest, body)
            case ("GET", ["api", "voice"]):
                return {"readAloud": False}
            case ("POST", ["api", "voice"]):
                return {"readAloud": bool(body.get("readAloud"))}
            case ("POST", ["api", "sidebar", "move"]):
                return {"ok": True}
            case ("GET", ["api", "models"]) if new:
                if f.state.get("emptyModels"):
                    return {"models": []}
                only = f.state.get("modelsOf")
                return {"default": "claude-opus-5-5", "models": [m for m in [
                    {"id": "claude-opus-5-5", "label": "Claude Opus 5.5", "provider": "claude", "available": True,
                     "efforts": ["low", "medium", "high", "max"], "defaultEffort": "medium"},
                    {"id": "claude-sonnet-5-5", "label": "Claude Sonnet 5.5", "provider": "claude", "available": True,
                     "efforts": ["low", "medium", "high"], "defaultEffort": "medium"},
                    {"id": "gpt-5.6", "label": "GPT-5.6", "provider": "codex", "available": True,
                     "efforts": ["low", "medium", "high", "xhigh"], "defaultEffort": "medium",
                     "tiers": [{"id": "priority", "name": "Fast"}, {"id": "ultrafast", "name": "Ultrafast"}]},
                    {"id": "gpt-6.3-astra", "label": "GPT-6.3-Astra", "provider": "codex", "available": True,
                     "efforts": ["low", "medium", "high", "xhigh"]},
                    # As the Gemini CLI names it: the version is only in the ID.
                    {"id": "gemini-4-neon-high", "label": "Gemini Neon", "provider": "gemini", "available": True,
                     "efforts": ["", "low", "medium", "high"], "defaultEffort": "high"}] if only in (None, m["provider"])]}
            case ("GET", ["api", "project", "icon"]) if new:
                if query.get("id") != "p_store":
                    return {"error": "the project has no icon"}, 404
                return lambda: self.picture(icon_png())
            case ("GET", ["api", "projects"]) if new:
                return {"projects": f.state["projects"]}
            case ("GET", ["api", "history"]) if new:
                return self.history_list(query.get("q", ""))
            case ("POST", ["api", "history", "open"]) if new:
                return self.history_open(body)
            case ("GET", ["api", "folders"]) if new:
                return self.folders_list(query.get("q", ""))
            case ("POST", ["api", "folders", "open"]) if new:
                return self.folders_open(body)
            case ("GET", ["api", "skills"]) if new:
                return self.skills(query.get("model") or query.get("agent") or "", query.get("cwd", ""), bool(query.get("host")))
            case ("POST", ["api", "skills", "expand"]) if new:
                return self.expand_skill(body)
            case ("GET", ["api", "mentions"]) if new:
                return self.mentions(query.get("q", ""))
            case ("GET", ["api", "usage"]) if new:
                return self.usage_summary()
            case ("POST", ["api", "upload"]) if new:
                f.uploads.append(query.get("name", ""))
                return {"id": f"up_{len(f.uploads)}", "url": f"/api/upload/up_{len(f.uploads)}"}
            case ("POST", ["api", "spawn"]):
                return self.spawn(body)
            case (_, ["api", "session", sid, *rest]):
                s = f.session(sid)
                if s is None:
                    return {"error": "no such session"}, 404
                return self.session_route(method, s, rest, query, body)
        return missing

    def history_list(self, q):
        f = self.fixture
        t = now()
        items = [
            {
                "key": s["id"],
                "kind": "terminal" if s.get("surface") == "terminal" else "chat",
                "origin": "tui" if s.get("surface") == "terminal" else "gui",
                "agent": "claude-code" if "claudeCode" in s.get("kind", {}) else "codex" if "codex" in s.get("kind", {}) else "gemini" if "gemini" in s.get("kind", {}) else "shell",
                "section": "today",
                "action": "unarchive" if s.get("settled") else "select",
                "title": s["title"],
                "project": s["cwd"].replace("/Users/sam", "~"),
                "cwd": s["cwd"],
                "ts": s["updatedAt"],
                "archived": bool(s.get("settled")),
                "closed": False,
                "working": False,
                "resumable": False,
            }
            for s in f.state["sessions"] if s.get("surface") != "note"
        ]
        items.append({
            "key": "t-closed-deploy",
            "kind": "chat",
            "origin": "gui",
            "agent": "claude-code",
            "section": "yesterday",
            "action": "reopen",
            "title": "Rollback worker queues after timeout",
            "project": "~/code/storefront",
            "cwd": "/Users/sam/code/storefront",
            "ts": t - 26 * 3600_000,
            "archived": False,
            "closed": True,
            "working": False,
            "resumable": False,
        })
        items.append({
            "key": "sid-codex-older",
            "sid": "sid-codex-older",
            "kind": "transcript",
            "origin": "tui",
            "agent": "codex",
            "section": "older",
            "action": "resumeTerminal",
            "altAction": "resumeChat",
            "title": "Migrate billing webhooks to idempotent keys",
            "project": "~/code/storefront",
            "cwd": "/Users/sam/code/storefront",
            "ts": t - 8 * 86400_000,
            "archived": False,
            "closed": False,
            "working": False,
            "resumable": True,
        })
        q = q.strip().lower()
        if q:
            matched = []
            for it in items:
                idx = it["title"].lower().find(q)
                if idx >= 0 or q in it["project"].lower():
                    c = dict(it, section="matches")
                    if idx >= 0:
                        c["highlights"] = [[idx, idx + len(q)]]
                    matched.append(c)
            items = matched
        return {"items": items, "total": len(items)}

    def history_open(self, body):
        f = self.fixture
        key = body.get("key", "")
        s = f.session(key)
        if s is not None:
            s["settled"] = False
            s.pop("archivedAt", None)
            f.row(s["id"])
            return f.public(s)
        t = now()
        sid = key if key.startswith("t-") else f"rs-{key}"
        s = {
            "id": sid,
            "kind": {"claudeCode": {}},
            "cwd": "/Users/sam/code/storefront",
            "projectID": f.state["projects"][0]["id"],
            "title": "Reopened session",
            "status": {"idle": {}},
            "createdAt": t,
            "updatedAt": t,
            "lastSeenAt": t,
            "pinned": False,
            "surface": "chat",
            "model": {"id": "claude-opus-5-5", "label": "Claude Opus 5.5"},
        }
        f.state["sessions"].insert(0, s)
        f.state["messages"][sid] = []
        f.row(sid)
        return f.public(s)

    def folders_list(self, q):
        f = self.fixture
        items = [
            {
                "name": p["name"],
                "path": p["root"],
                "displayPath": p["root"].replace("/Users/sam", "~"),
                "section": "projects",
                "git": True,
                "projectID": p["id"],
            }
            for p in f.state["projects"]
        ]
        extras = [
            {"name": "dirijor", "path": "/Users/sam/fun/dirijor", "displayPath": "~/fun/dirijor", "section": "recent", "git": True},
            {"name": "sandbox", "path": "/Users/sam/notes/sandbox", "displayPath": "~/notes/sandbox", "section": "results", "git": False},
        ]
        q = q.strip().lower()
        if not q:
            return {"indexing": False, "items": items + [extras[0]]}
        matched = []
        for it in items + extras:
            idx = it["name"].lower().find(q)
            if idx >= 0 or q in it["displayPath"].lower():
                c = dict(it, section="results")
                if idx >= 0:
                    c["highlights"] = [[idx, idx + len(q)]]
                matched.append(c)
        return {"indexing": False, "items": matched}

    def folders_open(self, body):
        f = self.fixture
        path = (body.get("path") or "").rstrip("/")
        if not path:
            return {"error": "missing folder path"}, 400
        name = path.rsplit("/", 1)[-1] or path
        existing = next((p for p in f.state["projects"] if p["root"] == path), None)
        if existing is None:
            existing = {"id": path, "name": name, "root": path}
            f.state["projects"].append(existing)
        return {"path": path, "projectID": existing["id"], "name": existing["name"]}

    def skills(self, model, cwd, remote=False):
        agent = "codex" if model.startswith(("gpt", "codex")) else "gemini" if model.startswith("gemini") else "claude"
        commands = [{"builtin": False, "skill": False, "userInvocationOnly": False, **c} for c in COMMANDS[agent]]
        return {"agent": agent, "cwd": cwd, "remote": remote, "commands": [] if remote else commands,
                "skills": [] if remote else [{"name": n, "description": d} for n, (d, _) in SKILLS.items()]}

    def mentions(self, typed):
        q = typed.lower()
        agents = [{"kind": "agent", "name": n, "detail": d, "provider": p} for n, d, p in AGENTS if q in n.lower()]
        paths = [(p.lower().rstrip("/").rfind("/") + 1 != p.lower().find(q), len(p), p) for p in PROJECT_FOLDERS + PROJECT_FILES if q in p.lower()]
        found = [{"kind": "folder" if p.endswith("/") else "file", "path": p} for _, _, p in sorted(paths)]
        return {"items": (agents[:4] + found)[:16], "indexing": False}

    def expand_skill(self, body):
        name = (body.get("name") or "").removeprefix(":")
        if name not in SKILLS:
            return {"error": "no such skill"}, 404
        return {"name": name, "description": SKILLS[name][0], "body": SKILLS[name][1], "truncated": False}

    def accounts(self, method, rest, body):
        """The agents' accounts, and logins that work after a moment."""
        f = self.fixture
        state = f.state.setdefault("accounts", {"rotate": False, "accounts": [
            {"id": "claude", "agent": "claude", "name": "sam@example.com", "active": True, "signedIn": True, "removable": False,
             "limitedUntil": now() + 150 * MINUTE},
            {"id": "a_work", "agent": "claude", "name": "sam@studio.example", "active": False, "signedIn": True, "removable": True,
             "hosts": ["build-box"]},
            {"id": "a_old", "agent": "claude", "name": "Claude 3", "active": False, "signedIn": False, "removable": True},
            {"id": "codex", "agent": "codex", "name": "sam@example.com", "active": True, "signedIn": True, "removable": False}]})
        agents = [{"id": i, "name": n, "installed": i != "grok"} for i, n in
                  (("claude", "Claude Code"), ("codex", "Codex"), ("gemini", "Gemini"), ("grok", "Grok Build"))]
        shown = lambda: {**copy.deepcopy(state), "agents": agents}
        find = lambda i: next((a for a in state["accounts"] if a["id"] == i), None)

        def use(account):
            for other in state["accounts"]:
                if other["agent"] == account["agent"]:
                    other["active"] = other is account

        match (method, rest):
            case ("GET", []):
                return shown()
            case ("POST", ["use" | "remove" as what]):
                account = find(body.get("id"))
                if not account:
                    return {"error": "That account isn't on your Mac any more."}, 404
                if what == "use" and not account["signedIn"]:
                    return {"error": "That account isn't signed in."}, 409
                if what == "use":
                    use(account)
                elif not account["removable"]:
                    return {"error": "This is the agent's own login. It can't be removed here."}, 409
                else:
                    state["accounts"].remove(account)
                    left = next((a for a in state["accounts"] if a["agent"] == account["agent"] and a["signedIn"]), None)
                    if account["active"] and left:
                        use(left)
                return shown()
            case ("POST", ["rotate"]):
                state["rotate"] = bool(body.get("on"))
                return shown()
            case ("POST", ["signin"]):
                t = now()
                s = {"id": f"s_login{t}", "kind": {"shell": {}}, "cwd": "/Users/sam", "projectID": "none", "title": "Sign in",
                     "status": {"idle": {}}, "createdAt": t, "updatedAt": t, "lastSeenAt": t, "pinned": False, "login": body}
                f.state["sessions"].insert(0, s)
                f.state["messages"][s["id"]] = []
                f.row(s["id"])
                return f.public(s)
            case ("POST", ["signin", "run"]):
                s = f.session(body.get("session"))
                if not s or "login" not in s:
                    return {"error": "This sign-in is over. Start it again."}, 409
                if not s.get("ran"):
                    s["ran"] = True

                    def worked():
                        s["done"] = True
                        f.publish("exit", {}, "terminal:" + s["id"])

                    threading.Timer(4, worked).start()
                return {"ok": True}
            case ("POST", ["signin", "end"]):
                s = f.session(body.get("session"))
                if s and s.pop("done", None):
                    login = s["login"]
                    if login.get("add"):
                        state["accounts"].append({"id": f"a_{now()}", "agent": login["agent"], "name": "new@example.com",
                                                  "active": False, "signedIn": True, "removable": True})
                    elif find(login.get("id")):
                        find(login["id"]).update(signedIn=True, name="old@example.com")
                return shown()
        return {"error": "no such endpoint"}, 404

    def usage_summary(self):
        day = int(time.time()) // 86400 * 86400
        costs = [2.14, 4.82, 3.35, 6.18, 1.92, 5.44, 4.62]
        tokens = [610_000, 1_420_000, 980_000, 1_890_000, 520_000, 1_640_000, 1_380_000]
        turns = [18, 41, 29, 54, 15, 47, 36]
        return {
            "today": {
                "costUsd": 4.62,
                "inputTokens": 248_000,
                "outputTokens": 42_500,
                "cacheReadTokens": 1_010_000,
                "cacheWriteTokens": 79_500,
                "turns": 36,
                "cacheSavingsUsd": 6.84,
            },
            "providers": [
                {"id": "claude", "name": "Claude", "costUsd": 3.48, "tokens": 980_000, "turns": 24},
                {"id": "codex", "name": "Codex", "costUsd": 0.92, "tokens": 310_000, "turns": 9},
                {"id": "gemini", "name": "Gemini", "costUsd": 0.22, "tokens": 90_000, "turns": 3},
            ],
            "models": [
                {"name": "claude-opus-4-6", "provider": "claude", "costUsd": 2.94, "tokens": 740_000, "turns": 17},
                {"name": "gpt-5.4", "provider": "codex", "costUsd": 0.92, "tokens": 310_000, "turns": 9},
                {"name": "claude-sonnet-4-6", "provider": "claude", "costUsd": 0.54, "tokens": 240_000, "turns": 7},
                {"name": "gemini-3.5-pro", "provider": "gemini", "costUsd": 0.22, "tokens": 90_000, "turns": 3},
            ],
            "days": [
                {"dayUnix": day - (6 - i) * 86400, "costUsd": costs[i], "tokens": tokens[i], "turns": turns[i]}
                for i in range(7)
            ],
        }

    def spawn(self, body):
        f = self.fixture
        if body.get("kind") == "note":
            if not f.state["takesNotes"]:
                return {"error": "unknown agent"}, 400
            sid = "note-" + (body.get("id") or str(now()))
            if not f.session(sid):
                home = next((p for p in f.state["projects"] if p["root"] == body.get("cwd")), {"id": "none", "root": ""})
                f.state["sessions"].insert(0, {
                    "id": sid, "kind": {"agent": {"id": "note"}}, "cwd": home["root"], "projectID": home["id"], "title": "",
                    "status": {"idle": {}}, "createdAt": now(), "updatedAt": now(), "pinned": False, "surface": "note", "noteId": sid})
                f.state["messages"][sid] = []
                f.write_note(sid, body.get("markdown") or "")
            return f.public(f.session(sid))
        prompt = body.get("prompt") or ""
        if body.get("id") and (started := f.session(f.state["spawned"].get(body["id"]))):
            return f.public(started)
        sid = f"s_new{len(f.state['sessions'])}"
        project = next((p for p in f.state["projects"] if p["root"] == body.get("cwd")), f.state["projects"][0])
        kind = {"claude-code": "claudeCode"}.get(body.get("kind"), body.get("kind") or "claudeCode")
        t = now()
        s = {"id": sid, "kind": {kind: {}}, "cwd": project["root"], "projectID": project["id"],
             "title": (body.get("title") or prompt.split("\n")[0])[:60] or "New session", "status": {"idle": {}},
             "createdAt": t, "updatedAt": t, "lastSeenAt": t, "pinned": False, "surface": body.get("surface") or "chat",
             "model": {"id": body.get("model") or "claude-opus-5-5", "label": "Claude Opus 5.5"}}
        f.state["sessions"].insert(0, s)
        f.state["messages"][sid] = []
        if body.get("id"):
            f.state["spawned"][body["id"]] = sid
        if prompt:
            f.state["messages"][sid].append({"id": "m_1", "role": "user", "text": prompt, "startedAt": t, "state": "done"})
            f.agent_turn(sid, "I read through the project first. I'll start with the smallest change that could work and show you the diff.")
        f.row(sid)
        return f.public(s)

    def session_route(self, method, s, rest, query, body):
        f = self.fixture
        sid, new = s["id"], not f.today
        log = f.state["messages"][sid]
        if s.get("refuses") and (rest[-1] in ("send", "input", "key", "resize", "refit") or
                                 rest == ["stream"] and s["refuses"][0] == 502):
            code, sentence = s["refuses"]
            return {"error": sentence}, code
        match (method, rest):
            case ("GET", ["skills"]) if new:
                return self.skills(query.get("model") or s.get("model", {}).get("id", ""), s["cwd"])
            case ("POST", ["skills", "expand"]) if new:
                return self.expand_skill(body)
            case ("GET", ["mentions"]) if new:
                return self.mentions(query.get("q", ""))
            case ("GET", ["preview"]) if new:
                return {"servers": PREVIEW_SERVERS.get(sid, [])}
            case ("GET", ["preview", port]) if new:
                if not any(str(x["port"]) == port for x in PREVIEW_SERVERS.get(sid, [])):
                    return {"error": f"nothing this session started listens on port {port}"}, 403
                if "diri-preview" not in (self.headers.get("Upgrade") or "").lower():
                    return {"error": "this route needs Upgrade: diri-preview"}, 400
                if port == "6006":  # listed a moment ago, stopped since
                    return {"error": "the server on port 6006 stopped"}, 502
                return lambda: self.preview_tunnel(int(port))
            case ("GET", ["screen"]):
                lines = terminal_lines(s)
                return {"text": "\n".join("".join(r["t"] for r in l["runs"]) for l in lines), "cols": 100, "rows": 40}
            case ("GET", ["grid"]):
                return self.snapshot(s)
            case ("GET", ["history"]):
                size = history_size(s)
                end = min(int(query.get("before", size)), size)
                start = max(0, end - int(query.get("limit", 200)))
                return {"lines": [log_line(i) for i in range(start, end)], "start": start, "historySize": size}
            case ("GET", ["stream"]):
                first = self.snapshot(s)
                return lambda: self.sse([("snapshot", first)], sid="terminal:" + sid)
            case ("GET", ["transcript"]):
                turns = [{"role": m["role"], "text": m["text"], "turn": i // 2 + 1} for i, m in enumerate(log)]
                return {"available": s["kind"] != {"shell": {}}, "turns": turns[-int(query.get("limit", 20)):]}
            case ("GET", ["note"]):
                return {"noteId": sid, "title": s["title"], **f.state["notes"][sid]}
            case ("PUT", ["note"]):
                note = f.state["notes"][sid]
                if note["version"] != body["version"]:
                    return {"noteId": sid, "title": s["title"], **note, "error": "the note changed on your Mac"}, 409
                return {"version": f.write_note(sid, body["markdown"])}
            case ("GET", ["spoken"]):
                return {"turn": None, "text": None}
            case ("GET", ["diff"]):
                patch = "".join(f"diff --git a/{p} b/{p}\n" + ("new file mode 100644\n--- /dev/null\n" if "-0,0" in t else f"--- a/{p}\n")
                                + f"+++ b/{p}\n{t}" for p, t in PATCH.items())
                return {"patch": patch if s.get("changes") else "", "repoRoot": s["cwd"], "truncated": False}
            case ("POST", ["seen"]):
                s["lastSeenAt"] = now()
                f.row(sid)
                return {"ok": True}
            case ("POST", ["try-again"]) if new:
                if not log or log[-1]["state"] != "failed":
                    return {"error": "There is nothing to try again."}, 409
                log.pop()
                f.agent_turn(sid, "Every price in the cart is rounded to the cent now, and the total adds up from the rounded prices.")
                return {"ok": True}
            case ("POST", ["kill"]):
                f.state["sessions"].remove(s)
                f.row(sid)
                return {"ok": True}
            case ("POST", ["send"]):
                if body.get("id") and body["id"] in f.state["sent"]:
                    return {"ok": True, "once": True}
                f.state["sent"].add(body.get("id"))
                f.state.setdefault("sends", []).append({"session": sid, **body})
                mode = body.get("mode") or "queue"
                working = "working" in s.get("status", {})
                if working and mode == "queue":
                    message = {"id": f"q_{len(log) + 1}", "role": "user", "text": body.get("text", ""), "startedAt": now(), "state": "queued"}
                    log.append(message)
                    f.changed(sid, message)
                    return {"ok": True, **({"once": True, "messageId": message["id"]} if new else {})}
                message = {"id": f"m_{len(log) + 1}", "role": "user", "text": body.get("text", ""), "startedAt": now(), "state": "done"}
                if body.get("attachments"):
                    message["attachments"] = [{"name": f"{name}.png", "url": f"/api/session/{sid}/attachment/{message['id']}/{i}"}
                                              for i, name in enumerate(body["attachments"])]
                log.append(message)
                f.changed(sid, message)
                reply = "Steered into the running turn. Adjusting now." if mode == "steer" else \
                        "Done. I made the change where you asked and ran the tests again; everything passes."
                f.agent_turn(sid, reply)
                return {"ok": True, **({"once": True, "messageId": message["id"]} if new else {})}
            case ("POST", ["input" | "key" | "resize" | "refit" | "scroll"]):
                if rest == ["input"] and "needsInput" in s["status"]:
                    f.agent_turn(sid, "Thanks. Carrying on from there.")
                return {"ok": True, "once": True}
        if not new:
            return {"error": "no such endpoint"}, 404
        match (method, rest):
            case ("GET", ["messages"]):
                meta = (f.state.get("meta") or {}).get(sid) or {}
                extra = {}
                if not query.get("before"):
                    if meta.get("todos"):
                        extra["todos"] = copy.deepcopy(meta["todos"])
                    if meta.get("plan"):
                        extra["plan"] = meta["plan"]
                if not s.get("paged"):
                    return {"messages": copy.deepcopy(log), "hasMore": False, "seq": f.state["seq"], **extra}
                end = next((i for i, m in enumerate(log) if m["id"] == query.get("before")), len(log))
                start = max(0, end - int(query.get("limit", 40)))
                return {"messages": copy.deepcopy(log[start:end]), "hasMore": start > 0, "seq": f.state["seq"], **extra}
            case ("GET", ["attachment", mid, n]):
                files = next((m.get("attachments") or [] for m in log if m["id"] == mid), [])
                if int(n) >= len(files) or files[int(n)]["name"] == "gone.png":
                    return {"error": "no such picture"}, 404
                return lambda: self.picture(shot_png(int(n)))
            case ("GET", ["messages", "stream"]):
                return lambda: self.sse([("side", f.side(sid))] if f.public(s).get("sideChat") else [], sid=sid)
            case ("GET", ["side"]):
                return f.side(sid)
            case ("POST", ["side", "ask"]):
                f.state.setdefault("asked", []).append(body)
                return f.side_ask(sid, body)
            case ("POST", ["side", "model"]):
                known = {"claude-opus-5-5": ("Claude Opus 5.5", "claude"), "claude-sonnet-5-5": ("Claude Sonnet 5.5", "claude"), "gpt-5.6": ("GPT-5.6", "codex")}
                if body.get("model") not in known:
                    return {"error": "that model isn't available on your Mac"}, 400
                label, provider = known[body["model"]]
                f.side(sid)
                f.state["seq"] += 1
                f.state["side"][sid].update(seq=f.state["seq"], model={"id": body["model"], "label": label, "provider": provider, **(
                    {"effort": body["effort"]} if body.get("effort") not in (None, "default") else {})})
                return f.side(sid)
            case ("POST", ["fork" | "retry" | "edit" as what]):
                return f.branch(s, what, body)
            case ("POST", ["plan"]):
                act = body.get("action")
                if act not in ("approve", "dismiss"):
                    return {"error": "action must be approve or dismiss"}, 400
                meta = (f.state.get("meta") or {}).setdefault(sid, {})
                if not meta.get("plan"):
                    return {"error": "no pending plan"}, 409
                meta.pop("plan", None)
                f.publish("meta", {"todos": meta.get("todos") or [], "plan": None}, sid)
                if act == "approve":
                    f.agent_turn(sid, "Approved. I'm implementing the per-line tax rounding now.")
                return {"ok": True}
            case ("POST", ["approval"]):
                if (s.get("approval") or {}).get("id") != body.get("id"):
                    return {"error": "already answered"}, 409
                allowed = body.get("decision") != "deny"
                log[-1].setdefault("asked", []).append(
                    {"question": s["approval"]["detail"], "answer": "Allowed" if allowed else "Denied", "denied": not allowed})
                f.agent_turn(sid, "The table is on staging and the picker works with real rows: 3 saved addresses, the last used one first."
                             if allowed else "All right, I won't touch staging. I'll test against a local copy instead.")
                return {"ok": True}
            case ("POST", ["answer"]):
                f.state.setdefault("answers", []).append(body)
                if (s.get("ask") or {}).get("id") != body.get("id"):
                    return {"error": "already answered"}, 409
                for a in body.get("answers", []):
                    log[-1].setdefault("asked", []).append(
                        {"question": a["question"], "answer": ", ".join(a.get("labels") or []) or a.get("text", ""), "denied": False})
                f.agent_turn(sid, "Good, that keeps it simple. I'll add the brightness check to the upload step.")
                return {"ok": True}
            case ("POST", ["stop"]):
                s.update(status={"idle": {}}, updatedAt=now())
                s.pop("activity", None)
                log[-1]["state"] = "done"
                f.changed(sid, log[-1])
                return {"ok": True}
            case ("POST", ["unqueue"]):
                mid = body.get("messageId")
                before = len(log)
                log[:] = [m for m in log if not (m.get("state") == "queued" and m["id"] == mid)]
                if len(log) == before:
                    return {"error": "already sent"}, 409
                f.state["seq"] += 1
                f.publish("removed", {"id": mid, "seq": f.state["seq"]}, sid)
                return {"ok": True}
            case ("POST", ["steer"]):
                mid = body.get("messageId")
                qmsg = next((m for m in log if m.get("state") == "queued" and m["id"] == mid), None)
                if not qmsg:
                    return {"error": "already sent"}, 409
                qmsg["steer"] = True
                f.changed(sid, qmsg)
                return {"ok": True}
            case ("POST", ["edit-queued"]):
                mid = body.get("messageId")
                text = (body.get("text") or "").strip()
                qmsg = next((m for m in log if m.get("state") == "queued" and m["id"] == mid), None)
                if not qmsg or not text:
                    return {"error": "already sent"}, 409
                qmsg["text"] = text
                f.changed(sid, qmsg)
                return {"ok": True}
            case ("GET", ["files"]):
                q = (query.get("q") or "").strip().lower()
                items = []
                for path, kind, _, data, status in fixture_workspace_files():
                    if q and q not in path.lower():
                        continue
                    items.append({"path": path, "name": path.split("/")[-1], "size": len(data), "kind": kind, "status": status})
                return {"root": s.get("cwd", "/repo"), "files": items, "truncated": False}
            case ("GET", ["file", "info"]):
                req_path = (query.get("path") or "").lstrip("./")
                hit = next((x for x in fixture_workspace_files() if x[0] == req_path or x[0].endswith("/" + req_path)), None)
                if not hit:
                    return {"error": "no such file"}, 404
                return {"path": hit[0], "name": hit[0].split("/")[-1], "size": len(hit[3]), "mime": hit[2], "kind": hit[1]}
            case ("GET", ["file"]):
                req_path = (query.get("path") or "").lstrip("./")
                hit = next((x for x in fixture_workspace_files() if x[0] == req_path or x[0].endswith("/" + req_path)), None)
                if not hit:
                    return {"error": "no such file"}, 404
                _, kind, mime, data, _ = hit
                def send_raw():
                    self.send_response(200)
                    self.send_header("Content-Type", mime)
                    self.send_header("Content-Length", str(len(data)))
                    self.send_header("Accept-Ranges", "bytes")
                    self.send_header("X-Diri-File-Kind", kind)
                    self.send_header("X-Diri-File-Size", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)
                return send_raw
            case ("POST", ["model"]):
                labels = {"claude-opus-5-5": "Claude Opus 5.5", "claude-sonnet-5-5": "Claude Sonnet 5.5", "gpt-5.6": "GPT-5.6",
                          "gpt-6.3-astra": "GPT-6.3-Astra", "gemini-4-neon-high": "Gemini Neon"}
                if s.get("surface", "chat") != "chat":
                    return {"error": "only a chat has a model to change"}, 400
                if body.get("model") not in labels:
                    return {"error": "that model isn't available on your Mac"}, 400
                m = {"id": body["model"], "label": labels[body["model"]]}
                if body.get("effort") and body.get("effort") != "default":
                    m["effort"] = body["effort"]
                if body.get("speed") and body.get("speed") != "default":
                    m["speed"] = body["speed"]
                s["model"] = m
                f.row(sid)
                return {"ok": True}
            case ("POST", ["settle"]):
                s["settled"] = bool(body.get("settled", True))
                f.row(sid)
                return {"ok": True}
            case ("POST", ["pin"]):
                s["pinned"] = bool(body.get("pinned", False))
                f.row(sid)
                return {"ok": True}
            case ("POST", ["rename"]):
                title = (body.get("title") or "").strip()
                if not title:
                    return {"error": "title must not be empty"}, 400
                s["title"] = title
                f.row(sid)
                return {"ok": True}
            case ("POST", ["unread"]):
                s["lastSeenAt"] = s["updatedAt"] - 1000
                f.row(sid)
                return {"ok": True}
            case ("POST", ["snooze"]):
                until = int(body.get("until") or 0)
                if until <= 0:
                    s.pop("snoozedUntil", None)
                else:
                    s["snoozedUntil"] = until * 1000
                f.row(sid)
                return {"ok": True}
            case ("POST", ["permission"]):
                mode = body.get("mode") or ""
                if mode not in ("full", "auto", "ask", "plan"):
                    return {"error": "mode must be full, auto, ask or plan"}, 400
                s["permMode"] = mode
                f.row(sid)
                return {"ok": True}
            case ("GET", ["changes"]):
                now_changed = {p: t for p, t in {**PATCH, **f.state.get("patches", {})}.items() if t}
                files = [{"path": p, "status": "added" if "-0,0" in t else "modified", "binary": False,
                          "added": sum(l.startswith("+") for l in t.split("\n")),
                          "removed": sum(l.startswith("-") for l in t.split("\n"))} for p, t in now_changed.items()]
                return {"base": "HEAD", "files": files if s.get("changes") else []}
            case ("GET", ["changes", "file"]):
                return {"patch": {**PATCH, **f.state.get("patches", {})}.get(query.get("path"), ""), "truncated": False}
        return {"error": "no such endpoint"}, 404

    def snapshot(self, s):
        size = history_size(s)
        lines = [log_line(i) for i in range(size, size + 40)] if size else terminal_lines(s)
        rows = 40
        padded = lines + [{"runs": []}] * (rows - len(lines))
        return {"cols": 100, "rows": rows, "seq": 1, "historySize": size, "cursor": {"x": 2, "y": max(0, len(lines) - 3),
                "visible": True, "shape": "bar"}, "modes": {"altScreen": not size}, "lines": padded[:rows]}

    def preview_tunnel(self, port):
        """The tunnel a Mac opens to a dev server, with a tiny made-up site at the other end."""
        self.send_response_only(101)
        self.send_header("Upgrade", "diri-preview")
        self.send_header("Connection", "Upgrade")
        self.end_headers()
        self.wfile.flush()
        self.close_connection = True
        try:
            while True:
                line = self.rfile.readline(8192)
                if not line:
                    return
                if not line.strip():
                    continue
                path = line.split(b" ")[1].decode()
                while self.rfile.readline(8192).strip():
                    pass
                status, ctype, body, extra = preview_page(port, path)
                head = f"HTTP/1.1 {status} {'OK' if status == 200 else 'Found' if status == 302 else 'Not Found'}\r\n"
                head += f"Content-Type: {ctype}\r\nContent-Length: {len(body)}\r\nCache-Control: no-store\r\n{extra}\r\n"
                self.wfile.write(head.encode() + body)
                self.wfile.flush()
        except OSError:
            pass

    def do_GET(self):
        self.handle_any("GET")

    def do_POST(self):
        self.handle_any("POST")

    def do_PUT(self):
        self.handle_any("PUT")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--port", type=int, default=7391)
    parser.add_argument("--settled", type=int, default=0, help="add this many settled 1.0 sessions")
    parser.add_argument("--today", action="store_true", help="only the routes a Diri 1.0 Mac has")
    parser.add_argument("--also-port", type=int, help="serve a second Mac on this port")
    options = parser.parse_args()
    Fixture.settled = options.settled
    Handler.fixture = Fixture(options.today)
    ThreadingHTTPServer.daemon_threads = True
    if options.also_port:
        second = type("LaptopHandler", (Handler,), {"fixture": Fixture(options.today, laptop=True)})
        threading.Thread(target=ThreadingHTTPServer(("127.0.0.1", options.also_port), second).serve_forever, daemon=True).start()
    ThreadingHTTPServer(("127.0.0.1", options.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
