#!/usr/bin/env python3
"""Writes the synthetic state files the Odin bench loads (never the user's state).

usage: make_states.py <out_dir> <project_dir>

seeded.json   1 project, 5 short threads (ADEMark A5 seed: 5 idle threads)
scale20.json  the same project with 20 short threads (A10)
long.json     seeded + one thread of 2,000 messages, one in five with a code block (A11)
streams.json  seeded + 5 running threads whose last assistant message is empty (A7/A8)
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
