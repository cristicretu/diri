#!/usr/bin/env python3
"""Writes the synthetic state files the Odin bench loads (never the user's state).

usage: make_states.py <out_dir> <project_dir>

seeded.json   1 project, 5 short threads (ADEMark A5 seed: 5 idle threads)
scale20.json  the same project with 20 short threads (A10)
long.json     seeded + one thread of 2,000 messages, one in five with a code block (A11)
streams.json  seeded + 5 running threads whose last assistant message is empty (A7/A8)
canvas.json   46 threads in 7 projects, some running (--bench canvas)
canvas-still.json  the same with nothing running, for the canvas idle count
"""
import json, os, sys

out, proj = sys.argv[1], sys.argv[2]
os.makedirs(out, exist_ok=True)
MODEL = "claude-opus-5-5"


def thread(i, msgs, running=False, title=None):
    return {
        "id": f"t-bench-{i}", "group_idx": 0, "title": title or f"Seed thread {i}",
        "cwd": proj, "model_id": MODEL, "last_provider": "claude",
        "claude_sid": "", "codex_sid": "", "gemini_sid": "",
        "running": running, "pinned": False, "archived": False, "last_error": "",
        "updated_at": 1796700000 - i, "ctx_used": 0, "ctx_window": 0, "ctx_model": "",
        "messages": msgs,
    }


def seed_msgs():
    return [
        {"from_user": True, "model_id": MODEL, "text": "replay:seed", "steps": []},
        {"from_user": False, "model_id": MODEL, "text": "The repository is unchanged.", "steps": ["Read README.md"]},
    ]


def long_msgs(n_pairs=1000):
    msgs = []
    for k in range(n_pairs):
        msgs.append({"from_user": True, "model_id": MODEL, "text": f"Step {k}: read the next file and report.", "steps": []})
        body = f"Step {k} read src/module_{k % 37}.ts. It exports {k % 7 + 1} functions and has no side effects."
        if k % 5 == 0:
            body += f"\n\n```ts\nexport function f{k}(x: number): number {{\n  return x * {k % 11} + 1;\n}}\n```"
        if k == n_pairs - 1:
            body += "\n\nLONGTHREAD-END"
        msgs.append({"from_user": False, "model_id": MODEL, "text": body, "steps": [f"Read src/module_{k % 37}.ts"]})
    return msgs


def state(threads, active=""):
    return {
        "version": 1,
        "prefs": {"onboarding_completed": True, "dark_mode": True, "theme_preset": 0, "tint_surfaces": True,
                  "full_width": False, "ui_zoom": 1.0, "sidebar_side": 0, "sidebar_width": 244.0, "size_tier": 0,
                  "locale": 0, "alerts_on": False, "sounds_on": False, "auto_speak": False, "followup_mode": 0,
                  "default_model": MODEL, "last_active_thread_id": active},
        "groups": [{"name": "arena", "path": proj}],
        "threads": threads,
    }


def write(name, st):
    with open(os.path.join(out, name), "w") as f:
        json.dump(st, f)


write("seeded.json", state([thread(i, seed_msgs()) for i in range(5)], "t-bench-0"))
write("scale20.json", state([thread(i, seed_msgs()) for i in range(20)], "t-bench-0"))
write("long.json", state([thread(i, seed_msgs()) for i in range(5)] + [thread(5, long_msgs(), title="Long thread")], "t-bench-0"))
streams = [thread(10 + i, seed_msgs() + [
    {"from_user": True, "model_id": MODEL, "text": f"replay:stream-{i + 1}", "steps": []},
    {"from_user": False, "model_id": MODEL, "text": "", "steps": []},
], running=True, title=f"Stream {i + 1}") for i in range(5)]
write("streams.json", state(streams + [thread(i, seed_msgs()) for i in range(5)], "t-bench-10"))

# canvas.json: 46 threads in 7 projects with varied replies, for the canvas bench and its stills
# (src/canvas.odin). The bench adds 4 terminals and marks some threads waiting or done.
CANVAS_PROJECTS = ["api", "web", "ios", "infra", "billing", "docs", "design-system"]
CANVAS_TITLES = [
    "Fix flaky invoice rounding test", "Add rate limits to /v2/search", "Migrate sessions to Postgres 17",
    "Explain the retry policy", "Profile cold start on Linux", "Rename tenant to workspace",
    "Dark mode for the settings page", "Make the table header sticky", "Lazy-load the charts",
    "Fix focus ring on Safari", "Audit bundle size", "Empty state for projects",
    "Crash on rotate in the composer", "Widget for today's usage", "Fix keyboard avoidance",
    "TestFlight build notes", "Terraform plan for the new region", "Rotate the staging certs",
    "Why is the queue backing up", "Alert on p99 latency", "Shrink the CI cache",
    "Proration on plan change", "Refund flow for annual plans", "Tax IDs for EU customers",
    "Webhook retries for failed charges", "Write the pagination guide", "Fix broken links in the API docs",
    "Changelog for 2.4", "Button sizes in the compact tier", "Tokens for the new palette",
    "Icon audit", "Focus states for menus", "Investigate slow /orders", "Backfill the audit log",
    "Feature flag for new search", "Clean up the onboarding copy", "Billing emails in Spanish",
    "Contrast check for light theme", "Cache the avatar images", "Retry budget for the importer",
    "Dedupe the event stream", "Spike: SQLite for drafts", "Remove the old exporter",
    "Usage report as CSV", "Fix the date picker in Firefox", "Upgrade the Go toolchain",
]
CANVAS_REPLIES = [
    "The rounding happens per line, so long invoices drift by a cent. I changed `sum_lines()` to keep integer cents and round once at the end.\n\n- `ledger/total.go`: integer cents\n- `ledger/total_test.go`: 12 new cases\n\nAll 214 tests pass.",
    "Here is the plan:\n\n1. Add a token bucket per API key in the gateway\n2. Return `429` with `Retry-After`\n3. Expose the limit in the response headers\n\n```go\nfunc (b *Bucket) Take(n int) bool {\n\tb.refill(time.Now())\n\tif b.tokens < n {\n\t\treturn false\n\t}\n\tb.tokens -= n\n\treturn true\n}\n```",
    "Cold start is 412 ms on the Linux runner. Most of it is font loading (180 ms) and the first shader compile (120 ms). Caching the compiled pipeline would cut about a quarter.",
    "I found 3 places that still say tenant:\n\n- the admin page title\n- two log lines in `worker/sync.ts`\n\nThe database column stays as is; only names users see change.",
    "Done. The header sticks below the toolbar and keeps its shadow only while the table is scrolled.",
    "The queue backs up because the importer retries every failure immediately. With a budget of 10% of requests the backlog cleared in 4 minutes in the replay.",
]


def canvas_thread(i, proj_idx):
    title = CANVAS_TITLES[i % len(CANVAS_TITLES)]
    reply = CANVAS_REPLIES[i % len(CANVAS_REPLIES)]
    msgs = [
        {"from_user": True, "model_id": MODEL, "text": title + ".", "steps": []},
        {"from_user": False, "model_id": MODEL, "text": reply, "steps": ["Read the code"]},
    ]
    if i % 3 == 0:
        msgs += [
            {"from_user": True, "model_id": MODEL, "text": "Looks good. Can you also add a test for the empty case?", "steps": []},
            {"from_user": False, "model_id": MODEL, "text": "Added `TestEmpty`: an empty input returns zero and no error. " + reply[:120], "steps": []},
        ]
    running = i % 8 == 5
    if running:
        msgs += [
            {"from_user": True, "model_id": MODEL, "text": "Go ahead.", "steps": []},
            {"from_user": False, "model_id": MODEL, "text": "Reading the failing cases first.", "steps": []},
        ]
    t = thread(100 + i, msgs, running=running, title=title)
    t["group_idx"] = proj_idx
    t["cwd"] = os.path.join(proj, CANVAS_PROJECTS[proj_idx])
    return t


canvas_sizes = [9, 8, 7, 7, 6, 5, 4]  # 46 threads
canvas_threads, k = [], 0
for p, n in enumerate(canvas_sizes):
    for _ in range(n):
        canvas_threads.append(canvas_thread(k, p))
        k += 1
cst = state(canvas_threads, "t-bench-100")
cst["groups"] = [{"name": n, "path": os.path.join(proj, n)} for n in CANVAS_PROJECTS]
write("canvas.json", cst)
for t in cst["threads"]:
    t["running"] = False
write("canvas-still.json", cst)
