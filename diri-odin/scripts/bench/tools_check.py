#!/usr/bin/env python3
"""Can an agent in an Odin chat still find and call every Diri and computer-use tool?

The real Claude CLI runs behind a private daemon against the local fake API of tokens.py. The fake
model loads every tool through ToolSearch, as a real one does, then calls the ones that are safe to
call here. Also says whether Claude offers a tool that cannot work in a chat.

usage: tools_check.py --work DIR --arena DIR [--diri build/diri-odin]
"""
import argparse, json, os, re, shutil, subprocess, sys, threading, time
from http.server import ThreadingHTTPServer
import tokens

CALLS = [("diri_whoami", {}), ("diri_list_sessions", {}), ("diri_list_hosts", {}), ("diri_list_children", {}), ("diri_notes_list", {}),
         ("diri_list_schedules", {}), ("diri_list_event_sources", {}), ("diri_list_routes", {}), ("diri_list_route_runs", {}), ("diri_events_log", {}),
         ("diri_notes_create", {"title": "check", "markdown": "# One\n\ntwo", "open_in_split": "none"}),
         ("diri_schedule_agent", {"prompt": "say hi", "when": "every weekday at 9:00", "paused": True}), ("diri_list_schedules", {})]


def catalog(cmd):
    r = subprocess.run(cmd, input='{"jsonrpc":"2.0","id":2,"method":"tools/list"}\n', capture_output=True, text=True, timeout=10)
    return [t["name"] for t in json.loads(r.stdout.splitlines()[0])["result"]["tools"]]


class H(tokens.H):
    def reply_claude(self, b):
        res = [x for m in b.get("messages") or [] for x in (m["content"] if isinstance(m["content"], list) else []) if x.get("type") == "tool_result"]
        S = self.server
        S.offered |= {t.get("name") for t in b.get("tools") or []}
        S.results = [tokens.js(r.get("content")) for r in res]
        n = len(res)
        if "ToolSearch" not in S.offered: c = None
        elif n < len(S.loads): c = ("ToolSearch", {"query": "select:" + ",".join(S.loads[n]), "max_results": 50})
        elif n < len(S.loads) + len(CALLS):
            name, args = CALLS[n - len(S.loads)]; c = ("mcp__diri__" + name, args)
        else: c = None
        block = {"type": "tool_use", "id": f"toolu_{n}", "name": c[0], "input": {}} if c else {"type": "text", "text": ""}
        delta = {"type": "input_json_delta", "partial_json": json.dumps(c[1])} if c else {"type": "text_delta", "text": "done"}
        msg = {"id": f"msg_{n}", "type": "message", "role": "assistant", "model": b.get("model"), "content": [], "stop_reason": None,
               "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 1}}
        self.stream([{"type": "message_start", "message": msg}, {"type": "content_block_start", "index": 0, "content_block": block},
                     {"type": "content_block_delta", "index": 0, "delta": delta}, {"type": "content_block_stop", "index": 0},
                     {"type": "message_delta", "delta": {"stop_reason": "tool_use" if c else "end_turn", "stop_sequence": None}, "usage": {"output_tokens": 5}},
                     {"type": "message_stop"}])
        if not c and n: S.done.set()


ap = argparse.ArgumentParser()
ap.add_argument("--work", required=True); ap.add_argument("--arena", required=True); ap.add_argument("--diri", default="build/diri-odin")
a = ap.parse_args()
a.diri = os.path.abspath(a.diri); a.arena = os.path.realpath(a.arena); a.work = os.path.realpath(a.work)
shutil.rmtree(a.work, ignore_errors=True); os.makedirs(f"{a.work}/home/.claude"); os.makedirs(f"{a.work}/bin")
os.symlink(os.path.realpath(shutil.which("claude")), f"{a.work}/bin/claude")
names = ["mcp__diri__" + n for n in catalog([a.diri, "--mcp", "--sock", "/nonexistent"])]
names += ["mcp__diri-computer-use__" + n for n in catalog([f"{os.path.dirname(a.diri)}/cua/diri-cua", "mcp"])]
srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
srv.read_files, srv.cwd, srv.offered, srv.results, srv.done = False, a.arena, set(), [], threading.Event()
srv.loads = [names[i:i + 12] for i in range(0, len(names), 12)]
threading.Thread(target=srv.serve_forever, daemon=True).start()
env = {"HOME": f"{a.work}/home", "PATH": f"{a.work}/bin:/usr/bin:/bin", "USER": "bench", "ANTHROPIC_API_KEY": "sk-bench-dummy",
       "ANTHROPIC_BASE_URL": f"http://127.0.0.1:{srv.server_port}", "ENABLE_TOOL_SEARCH": "true",
       "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1", "DISABLE_AUTOUPDATER": "1"}
d = tokens.Daemon(a, env)
try:
    d.send("hi", tokens.MODEL, "t-1796700000-c1"); finished = srv.done.wait(60)
finally: d.stop()
found = " ".join(srv.results[:len(srv.loads)])
missing = [n for n in names if f'"{n}"' not in found]
bad = []
for (name, _), r in zip(CALLS, srv.results[len(srv.loads):]):
    if re.search(r"tool_use_error|InputValidationError|Cannot connect|No such tool|Unknown tool", r): bad.append(name)
    print(f"  {name}: {r[:110]}")
dead = sorted(srv.offered & {"ScheduleWakeup", "CronCreate", "ReportFindings"})
print(f"tools found {len(names) - len(missing)} of {len(names)}, calls answered {len(srv.results) - len(srv.loads)} of {len(CALLS)}, failed {bad}, missing {missing}, dead tools offered {dead}")
sys.exit(0 if finished and not (missing or bad or dead) else 1)
