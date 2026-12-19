#!/usr/bin/env python3
"""Fills a scratch HOME with made-up projects, chats and a stand-in `claude` for the platform runs.

usage: seed_demo.py HOME [--side left|right] [--theme dark|light]
Never point it at a real home: it refuses one that already has .diri-odin, unless it made it.
"""
import argparse, json, os, sys, time

ap = argparse.ArgumentParser()
ap.add_argument("home")
ap.add_argument("--side", default="left")
ap.add_argument("--theme", default="dark")
a = ap.parse_args()
home = os.path.abspath(a.home)
mark = os.path.join(home, ".made-by-seed-demo")
if os.path.exists(os.path.join(home, ".diri-odin")) and not os.path.exists(mark):
    sys.exit("seed_demo: %s is not a scratch home" % home)

def put(path, text, mode=0o644):
    path = os.path.join(home, path)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as f: f.write(text)
    os.chmod(path, mode)

put(".made-by-seed-demo", "")
AGENT = r'''
import json, sys, time
if any(a in sys.argv for a in ("--version", "-v")): print("0.0.0 (stand-in)"); sys.exit()
def out(**o): sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def ev(e): out(type="stream_event", event=e, parent_tool_use_id=None)
def say(t):
    ev({"type": "message_start"})
    ev({"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}})
    for w in t.split(" "):
        ev({"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": w + " "}})
        time.sleep(0.03)
    out(type="assistant", message={"role": "assistant", "content": [{"type": "text", "text": t}]}, session_id="demo")
if "stream-json" not in sys.argv or "--input-format" not in sys.argv: sys.exit()
out(type="system", subtype="init", session_id="demo")
def model(value, id, name, **o): return dict(value=value, resolvedModel=id, displayName=name, supportsEffort=True, supportedEffortLevels=["low", "medium", "high", "xhigh", "max"], **o)
MODELS = [model("opus", "claude-opus-5-5", "Opus 5.5"), model("fable", "claude-fable-5-2", "Fable 5.2"), model("sonnet", "claude-sonnet-5-5", "Sonnet 5.5"), model("haiku", "claude-haiku-5-5", "Haiku 5.5")]
for line in sys.stdin:
    try: m = json.loads(line)
    except ValueError: continue
    if m.get("type") == "control_request":
        out(type="control_response", response={"subtype": "success", "request_id": m.get("request_id"), "response": {"models": MODELS} if m.get("request", {}).get("subtype") == "initialize" else {}})
    if m.get("type") != "user": continue
    out(**{**m, "isReplay": True, "parent_tool_use_id": None})
    if "Take your time" in line: time.sleep(25) # working, with nothing to show for it yet
    say("The queue drains in order now, and a failed upload goes to the back of it instead of blocking the rest.")
    out(type="result", subtype="success", is_error=False, result="", session_id="demo")
'''
put(".local/bin/claude.py", AGENT)
if os.name == "nt":
    put(".local/bin/claude.cmd", '@"%s" "%%~dp0claude.py" %%*\n' % sys.executable)
else:
    put(".local/bin/claude", '#!/bin/sh\nexec %s "%s/.local/bin/claude.py" "$@"\n' % (sys.executable, home), 0o755)

put(".codex/models_cache.json", json.dumps({"fetched_at": "2026-12-01T00:00:00Z", "models": [{"slug": s, "display_name": n, "visibility": "list", "priority": i,
    "supported_reasoning_levels": [{"effort": e} for e in ("low", "medium", "high")]} for i, (s, n) in enumerate([("gpt-6.2-sol", "GPT-6.2-Sol"), ("gpt-6.2-astra", "GPT-6.2-Astra")])]}))

now = int(time.time())
projects = ["website", "api", "mobile"]
for p in projects:
    put("code/%s/README.md" % p, "A made-up project.\n")
    put("code/%s/src/client.ts" % p, "export const retries = 3\n")

LONG = """The retry sits in three callers today: upload, session refresh and the queue. Each has its own backoff, so a slow server sees three different patterns at once.

I moved it into the client:

```ts
export async function request(path: string, opts: Options = {}) {
  for (let attempt = 0; ; attempt++) {
    const res = await fetch(base + path, opts)
    if (res.ok || attempt === opts.retries) return res
    await sleep(backoff(attempt))
  }
}
```

- Uploads keep their longer limit of 5 tries.
- Session refresh gives up after the first 401.
- The queue no longer sleeps between jobs."""
chats = [
    (0, 60, "Move the retry into the client", [("Move the retry into the client, and keep the longer limit for uploads.", LONG)]),
    (0, 1500, "Pricing page copy", [("Shorten the pricing page.", "Cut the page to three plans and one table.")]),
    (0, 9000, "Fix the login redirect", [("Login loses the page I came from.", "The redirect dropped the query string. It keeps it now.")]),
    (0, 90000, "Image sizes on the blog", [("The blog is slow on phones.", "Every post serves two sizes.")]),
    (1, 420, "Rate limits for the public API", [("Add rate limits.", "Limits are per key, 60 a minute.")]),
    (1, 5400, "Why is the health check slow?", [("Why is the health check slow?", "It waits for a cold connection. A pooled one takes 4 ms.")]),
    (1, 12000, "Webhook retries", [("Retry failed webhooks.", "Failed deliveries retry for a day.")]),
    (2, 3000, "Offline drafts", [("Keep drafts offline.", "Drafts are saved on the phone and sent later.")]),
    (2, 40000, "Share sheet crash", [("The share sheet crashes.", "The crash came from a nil preview image.")]),
]
model = "claude-opus-5-5"
def folder(p): return os.path.join(home, "code", p).replace("\\", "/")
def message(user, text):
    return {"from_user": user, "model_id": model, "text": text, "steps": [] if user else ["Read README.md", "Edited src/client.ts"]}
state = {
    "version": 1,
    "prefs": {"onboarding_completed": True, "dark_mode": a.theme == "dark", "theme_preset": 0, "tint_surfaces": True, "full_width": False, "ui_zoom": 1.0,
        "sidebar_side": 1 if a.side == "right" else 0, "sidebar_width": 244.0, "size_tier": 0, "locale": 0, "alerts_on": False, "sounds_on": False, "auto_speak": False,
        "followup_mode": 0, "default_model": model, "last_active_thread_id": "t-demo-0"},
    "groups": [{"name": p, "path": folder(p)} for p in projects],
    "threads": [{
        "id": "t-demo-%d" % i, "group_idx": g, "title": title, "cwd": folder(projects[g]), "model_id": model, "last_provider": "claude",
        "claude_sid": "", "codex_sid": "", "gemini_sid": "", "running": False, "pinned": False, "archived": False, "last_error": "", "updated_at": now - ago,
        "ctx_used": 0, "ctx_window": 0, "ctx_model": "", "messages": [m for q, r in msgs for m in (message(True, q), message(False, r))],
    } for i, (g, ago, title, msgs) in enumerate(chats)],
}
put(".diri-odin/state.json", json.dumps(state), 0o600)
